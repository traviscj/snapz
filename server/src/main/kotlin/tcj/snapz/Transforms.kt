package tcj.snapz

import com.google.common.util.concurrent.AbstractIdleService
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.client.j2se.BufferedImageLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.multi.GenericMultipleBarcodeReader
import java.awt.image.BufferedImage
import java.sql.Connection
import java.sql.ResultSet
import java.time.Clock
import java.time.Instant
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import javax.inject.Inject
import javax.inject.Singleton
import kotlin.math.ln
import misk.exceptions.BadRequestException
import misk.exceptions.NotFoundException
import misk.logging.getLogger

// ---------------------------------------------------------------------------------------------
// The transform model, as events:
//
//   transform_intents  "run transform T on photo P as it stands at version V"   (append-only)
//   transform_results  "T ran for intent I: status, extracted data, maybe a new version"
//
// Nothing is updated in place, so a photo's whole processing history is the two streams joined,
// and both are feeds: an external worker is a consumer of `intents` that posts results.
//
// Two kinds of transform:
//   extract  reads pixels/metadata, returns data (optionally a meta_patch merged into photo.meta)
//   rewrite  returns a new image, which becomes a child version of the one it read
//
// A collection carries an ordered chain of transforms. Entering the collection queues link 0;
// each result queues the next link against the photo as the previous one left it. A link ends
// the chain by answering `halt` (or failing) — the interceptor that doesn't call proceed().
// ---------------------------------------------------------------------------------------------

data class TransformDto(val name: String, val kind: String, val description: String?, val builtin: Boolean, val updated_at: String)

data class ChainLinkDto(val position: Int, val transform: String, val params: Map<String, Any?>?)

data class VersionDto(
  val token: String,
  val parent: String?,
  val transform: String?,
  val sha256: String,
  val content_type: String,
  val bytes: Long,
  val width: Int?,
  val height: Int?,
  val current: Boolean,
  val url: String,
  val thumb_url: String,
  val preview_url: String,
  val created_at: String,
)

data class ResultDto(
  val intent: String,
  val photo: String?,
  val transform: String,
  val status: String,
  val data: Any?,
  val output_version: String?,
  val error: String?,
  val worker: String?,
  val created_at: String,
  val feed_sync_id: Long?,
)

data class IntentDto(
  val token: String,
  /** Photo token; null once the photo has been purged. */
  val photo: String?,
  val collection: String?,
  /** The version this intent reads. */
  val version: String?,
  val input_url: String?,
  val transform: String,
  val params: Map<String, Any?>?,
  val origin: String,
  val chain_position: Int?,
  /** pending until a result exists, then the latest result's status. */
  val state: String,
  val results: List<ResultDto>,
  val created_at: String,
  val feed_sync_id: Long?,
)

/**
 * An image made from a photo that is not a version of it (a crop, a rendering of what a transform
 * found): attached to the version it was made from, never current, replaced when the transform
 * runs again on that version.
 */
data class DerivedDto(
  val token: String,
  /** The version it was made from. */
  val version: String?,
  val transform: String,
  val key: String,
  /** Where in that version it came from: [x, y, w, h] as fractions of the upright image, if it is a part of it. */
  val region: List<Double>?,
  val data: Any?,
  val sha256: String,
  val content_type: String,
  val bytes: Long,
  val width: Int?,
  val height: Int?,
  val url: String,
  val thumb_url: String,
  val preview_url: String,
  val created_at: String,
)

data class PhotoHistory(val photo: String, val current_version: String?, val versions: List<VersionDto>, val intents: List<IntentDto>, val derived: List<DerivedDto> = listOf())

val RESULT_STATUSES = setOf("ok", "skipped", "halt", "error")
val TRANSFORM_KINDS = setOf("extract", "rewrite", "derive")
private val TRANSFORM_NAME = Regex("^[a-z0-9][a-z0-9_.-]{0,63}$")
private val DERIVED_KEY = Regex("^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")

@Singleton
class TransformStore @Inject constructor(
  private val db: Db,
  private val clock: Clock,
  private val config: SnapzConfig,
  private val json: Json,
  private val lineage: Lineage,
  private val photos: PhotoStore,
  private val collections: CollectionStore,
) {
  // ---- library

  fun list(): List<TransformDto> = db.tx { c ->
    c.select("SELECT * FROM transforms ORDER BY builtin DESC, name") {
      TransformDto(it.getString("name"), it.getString("kind"), it.getString("description"), it.getBoolean("builtin"), iso(it.getLong("updated_at_ms")))
    }
  }

  /** Workers call this on startup, so the library lists whatever is actually out there. */
  fun register(name: String, kind: String, description: String?, builtin: Boolean = false) {
    if (!TRANSFORM_NAME.matches(name)) throw BadRequestException("bad transform name '$name': want ${TRANSFORM_NAME.pattern}")
    if (kind !in TRANSFORM_KINDS) throw BadRequestException("kind must be one of $TRANSFORM_KINDS")
    val now = clock.millis()
    db.tx { c ->
      val existing = c.select("SELECT builtin FROM transforms WHERE name = ?", listOf(name)) { it.getBoolean(1) }.firstOrNull()
      if (existing == true && !builtin) throw BadRequestException("'$name' is a built-in transform")
      c.exec(
        """
        INSERT INTO transforms (name, kind, description, builtin, created_at_ms, updated_at_ms) VALUES (?,?,?,?,?,?)
        ON DUPLICATE KEY UPDATE kind = VALUES(kind), description = VALUES(description), builtin = VALUES(builtin), updated_at_ms = VALUES(updated_at_ms)
        """.trimIndent(),
        listOf(name, kind, description, builtin, now, now),
      )
    }
  }

  /**
   * Forget an external transform that no worker answers for any more. It comes off every chain (the
   * links after it close up), the intents it never completed go, with whatever skips and failures
   * they collected, and so does its registration. What it did stays: an intent with an ok result,
   * and the version or derived images that came of it, is history. A worker that still has the
   * transform puts it back by registering. Returns (chain links removed, intents deleted).
   */
  fun unregister(name: String): Pair<Int, Int> = db.tx { c ->
    val builtin = c.select("SELECT builtin FROM transforms WHERE name = ? FOR UPDATE", listOf(name)) { it.getBoolean(1) }.firstOrNull()
      ?: throw NotFoundException("no transform '$name' (see GET /api/transforms)")
    if (builtin) throw BadRequestException("'$name' is a built-in transform")
    var links = 0
    c.select("SELECT DISTINCT collection_id FROM collection_transforms WHERE transform = ?", listOf(name)) { it.getLong(1) }.forEach { cid ->
      val keep = c.select("SELECT transform, params FROM collection_transforms WHERE collection_id = ? AND transform <> ? ORDER BY position", listOf(cid, name)) { it.getString(1) to it.getString(2) }
      links += c.exec("DELETE FROM collection_transforms WHERE collection_id = ?", listOf(cid)) - keep.size
      keep.forEachIndexed { i, (t, params) -> c.exec("INSERT INTO collection_transforms (collection_id, position, transform, params) VALUES (?,?,?,?)", listOf(cid, i, t, params)) }
    }
    val dead = c.select(
      "SELECT i.id FROM transform_intents i WHERE i.transform = ? AND NOT EXISTS (SELECT 1 FROM transform_results r WHERE r.intent_id = i.id AND r.status = 'ok')",
      listOf(name),
    ) { it.getLong(1) }
    dead.chunked(500).forEach { ids ->
      val q = ids.joinToString(",") { "?" }
      c.exec("DELETE FROM transform_results WHERE intent_id IN ($q)", ids)
      c.exec("DELETE FROM transform_intents WHERE id IN ($q)", ids)
    }
    c.exec("DELETE FROM transforms WHERE name = ?", listOf(name))
    links to dead.size
  }

  private fun requireTransform(c: Connection, name: String) {
    if (c.select("SELECT 1 FROM transforms WHERE name = ?", listOf(name)) { 1 }.isEmpty()) throw NotFoundException("no transform '$name' (see GET /api/transforms)")
  }

  // ---- chains

  fun chain(vaultId: Long, collection: String): List<ChainLinkDto> = db.tx { c -> chain(c, collections.idOf(c, vaultId, collection)) }

  private fun chain(c: Connection, collectionId: Long) =
    c.select("SELECT position, transform, params FROM collection_transforms WHERE collection_id = ? ORDER BY position", listOf(collectionId)) {
      ChainLinkDto(it.getInt(1), it.getString(2), it.getString(3)?.let(json::parseObject))
    }

  /** Replaces the whole chain. Photos already in the collection are not re-run (see [backfill]); new arrivals are. */
  fun setChain(vaultId: Long, collection: String, links: List<Pair<String, Map<String, Any?>?>>): List<ChainLinkDto> = db.tx { c ->
    val cid = collections.idOf(c, vaultId, collection)
    links.forEach { requireTransform(c, it.first) }
    c.exec("DELETE FROM collection_transforms WHERE collection_id = ?", listOf(cid))
    links.forEachIndexed { i, (name, params) ->
      c.exec("INSERT INTO collection_transforms (collection_id, position, transform, params) VALUES (?,?,?,?)", listOf(cid, i, name, params?.let(json::write)))
    }
    chain(c, cid)
  }

  /**
   * Start the chain for photos that were already in the collection when it was set. By default
   * only photos this collection's chain has never touched; [all] restarts it for every live photo.
   * Returns how many chains were started.
   */
  fun backfill(vaultId: Long, collection: String, all: Boolean): Int = db.tx { c ->
    val cid = collections.idOf(c, vaultId, collection)
    val untouched = if (all) "" else "AND NOT EXISTS (SELECT 1 FROM transform_intents i WHERE i.photo_id = p.id AND i.collection_id = p.collection_id AND i.origin = 'chain')"
    c.select("SELECT p.id FROM photos p WHERE p.collection_id = ? AND p.deleted_at_ms IS NULL $untouched ORDER BY p.id", listOf(cid)) { it.getLong(1) }
      .count { lineage.advanceChain(c, it, cid, null) != null }
  }

  /**
   * Run one transform over a collection, whether or not it is in the collection's chain.
   *
   * - incremental (the default): only photos it has not dealt with as they are now. A photo is
   *   left alone when this transform already has a request for the photo's current bytes that is
   *   still waiting or ended in anything but an error. So new photos, photos whose bytes changed
   *   since, and earlier failures get it; nothing is done twice.
   * - all: every live photo, again. For an extract that replaces what it wrote before (meta keys
   *   are overwritten); for a rewrite it adds a new version.
   *
   * Returns (queued, left alone).
   */
  fun apply(vaultId: Long, collection: String, transform: String, all: Boolean, params: Map<String, Any?>?, by: String?): Pair<Int, Int> = db.tx { c ->
    requireTransform(c, transform)
    val cid = collections.idOf(c, vaultId, collection)
    val live = c.select("SELECT p.id FROM photos p WHERE p.collection_id = ? AND p.deleted_at_ms IS NULL ORDER BY p.id", listOf(cid)) { it.getLong(1) }
    val done = if (all) setOf() else c.select(
      """
      SELECT DISTINCT p.id FROM photos p JOIN transform_intents i ON i.photo_id = p.id AND i.transform = ? AND i.version_id <=> p.current_version_id
      WHERE p.collection_id = ? AND p.deleted_at_ms IS NULL
        AND NOT EXISTS (SELECT 1 FROM transform_results r WHERE r.intent_id = i.id AND r.status = 'error')
      """.trimIndent(),
      listOf(transform, cid),
    ) { it.getLong(1) }.toSet()
    val todo = live.filter { it !in done }
    val text = params?.let(json::write)
    todo.forEach { lineage.addIntent(c, it, transform, text, "manual", null, null, by) }
    todo.size to live.size - todo.size
  }

  // ---- intents + results

  private val intentSelect = """
    SELECT i.*, p.token AS photo_token, p.sha256 AS photo_sha, c.slug AS collection_slug, v.token AS version_token
    FROM transform_intents i
    LEFT JOIN photos p ON p.id = i.photo_id
    LEFT JOIN collections c ON c.id = p.collection_id
    LEFT JOIN photo_versions v ON v.id = i.version_id
  """.trimIndent()

  private fun results(c: Connection, where: String, args: List<Any?>, tail: String = "ORDER BY r.id"): List<Pair<Long, ResultDto>> = c.select(
    """
    SELECT r.*, i.token AS intent_token, p.token AS photo_token, v.token AS out_token
    FROM transform_results r JOIN transform_intents i ON i.id = r.intent_id
    LEFT JOIN photos p ON p.id = r.photo_id LEFT JOIN photo_versions v ON v.id = r.output_version_id
    WHERE $where $tail
    """.trimIndent(),
    args,
  ) { rs ->
    rs.getLong("intent_id") to ResultDto(
      intent = rs.getString("intent_token"),
      photo = rs.getString("photo_token"),
      transform = rs.getString("transform"),
      status = rs.getString("status"),
      data = rs.getString("data")?.let(json::parse),
      output_version = rs.getString("out_token"),
      error = rs.getString("error"),
      worker = rs.getString("worker"),
      created_at = iso(rs.getLong("created_at_ms")),
      feed_sync_id = rs.longOrNull("feed_sync_id"),
    )
  }

  private fun intents(c: Connection, where: String, args: List<Any?>): List<IntentDto> {
    val rows = c.select("$intentSelect WHERE $where", args) { rs ->
      val photo = rs.getString("photo_token")
      val version = rs.getString("version_token")
      rs.getLong("id") to IntentDto(
        token = rs.getString("token"),
        photo = photo,
        collection = rs.getString("collection_slug"),
        version = version,
        input_url = if (photo != null && version != null) "/blobs/$photo?version=$version" else null,
        transform = rs.getString("transform"),
        params = rs.getString("params")?.let(json::parseObject),
        origin = rs.getString("origin"),
        chain_position = rs.intOrNull("chain_position"),
        state = "pending",
        results = listOf(),
        created_at = iso(rs.getLong("created_at_ms")),
        feed_sync_id = rs.longOrNull("feed_sync_id"),
      )
    }
    if (rows.isEmpty()) return listOf()
    val byIntent = results(c, "r.intent_id IN (${rows.joinToString(",") { it.first.toString() }})", listOf()).groupBy({ it.first }, { it.second })
    return rows.map { (id, dto) ->
      val rs = byIntent[id].orEmpty()
      dto.copy(results = rs, state = rs.lastOrNull()?.status ?: "pending")
    }
  }

  /** Slug of the vault an intent's photo lives in; null once the photo is purged. */
  fun vaultOfIntent(token: String): String? = db.tx { c ->
    c.select(
      "SELECT vt.slug FROM transform_intents i JOIN photos p ON p.id = i.photo_id JOIN collections c ON c.id = p.collection_id JOIN vaults vt ON vt.id = c.vault_id WHERE i.token = ?",
      listOf(token),
    ) { it.getString(1) }.firstOrNull()
  }

  fun intent(token: String): IntentDto = db.tx { c -> intents(c, "i.token = ?", listOf(token)).firstOrNull() } ?: throw NotFoundException("no intent '$token'")

  /** Ad-hoc request, outside any chain. */
  fun request(photoToken: String, transform: String, params: Map<String, Any?>?, by: String?): IntentDto = db.tx { c ->
    requireTransform(c, transform)
    val (pid, _) = photos.idOf(c, photoToken)
    if (c.select("SELECT 1 FROM photos WHERE id = ? AND deleted_at_ms IS NULL", listOf(pid)) { 1 }.isEmpty()) throw NotFoundException("photo '$photoToken' is in the trash")
    val token = lineage.addIntent(c, pid, transform, params?.let(json::write), "manual", null, null, by)
    intents(c, "i.token = ?", listOf(token)).first()
  }

  /** Intents with no result yet, oldest first. [builtinOnly] is what the in-process worker asks for. */
  fun pending(transform: String?, builtinOnly: Boolean, limit: Int, vaultId: Long? = null): List<IntentDto> = db.tx { c ->
    val conds = mutableListOf("NOT EXISTS (SELECT 1 FROM transform_results r WHERE r.intent_id = i.id)")
    val args = mutableListOf<Any?>()
    if (vaultId != null) { conds += "c.vault_id = ?"; args += vaultId }
    if (transform != null) { conds += "i.transform = ?"; args += transform }
    if (builtinOnly) conds += "i.transform IN (SELECT name FROM transforms WHERE builtin = 1)"
    intents(c, conds.joinToString(" AND ") + " ORDER BY i.id LIMIT ${limit.coerceIn(1, 500)}", args)
  }

  /**
   * Record what a transform did. Everything it implies happens in the same transaction: the new
   * version (for rewrites), the meta patch (for extractors), and queueing the chain's next link.
   * Results are append-only; a retry adds another row and the latest one is the intent's state.
   */
  fun addResult(
    intentToken: String,
    status: String,
    data: Any?,
    metaPatch: Map<String, Any?>?,
    error: String?,
    worker: String?,
    output: BlobInfo? = null,
    makeCurrent: Boolean = true,
  ): IntentDto {
    if (status !in RESULT_STATUSES) throw BadRequestException("status must be one of $RESULT_STATUSES")
    return db.tx { c ->
      val i = c.select("SELECT id, photo_id, version_id, transform, origin, collection_id, chain_position FROM transform_intents WHERE token = ? FOR UPDATE", listOf(intentToken)) { rs ->
        object {
          val id = rs.getLong("id"); val photoId = rs.getLong("photo_id"); val versionId = rs.getLong("version_id"); val transform = rs.getString("transform")
          val origin = rs.getString("origin"); val collectionId = rs.longOrNull("collection_id"); val position = rs.intOrNull("chain_position")
        }
      }.firstOrNull() ?: throw NotFoundException("no intent '$intentToken'")
      val photoCollection = c.select("SELECT collection_id FROM photos WHERE id = ? AND deleted_at_ms IS NULL", listOf(i.photoId)) { it.getLong(1) }.firstOrNull()
      val first = c.select("SELECT 1 FROM transform_results WHERE intent_id = ? AND status IN ('ok','skipped') LIMIT 1", listOf(i.id)) { 1 }.isEmpty()

      var outputId: Long? = null
      if (photoCollection != null) {
        // This answer is the transform's latest word on that version: derived images an earlier run left there go.
        if (status == "ok") c.exec("DELETE FROM photo_derived WHERE version_id = ? AND transform = ? AND intent_id <> ?", listOf(i.versionId, i.transform, i.id))
        if (output != null) outputId = lineage.addVersion(c, i.photoId, i.versionId, i.transform, output, makeCurrent)
        if (metaPatch != null && status == "ok") photos.patchMeta(c, i.photoId, metaPatch)
      }
      val token = intentToken
      c.insert(
        "INSERT INTO transform_results (intent_id, photo_id, transform, status, data, output_version_id, error, worker, created_at_ms, shard) VALUES (?,?,?,?,?,?,?,?,?,?)",
        listOf(i.id, i.photoId, i.transform, status, data?.let(json::write), outputId, error?.take(4000), worker?.take(128), clock.millis(), shardOf(token, config.snapz.feed_shards)),
      )
      // Advance once, and only while the photo is still where this chain started: a move begins
      // the destination's chain from the top, and the old one must not leak into it.
      if (first && status in setOf("ok", "skipped") && i.origin == "chain" && i.collectionId != null && photoCollection == i.collectionId) {
        lineage.advanceChain(c, i.photoId, i.collectionId, i.position)
      }
      intents(c, "i.id = ?", listOf(i.id)).first()
    }
  }

  /**
   * Attaches (or replaces) one derived image on the version an intent read. The intent is answered
   * separately, with a result: that is what says the set is complete and retires older ones.
   */
  fun addDerived(intentToken: String, key: String, blob: BlobInfo, region: List<Double>?, data: Any?): DerivedDto {
    if (!DERIVED_KEY.matches(key)) throw BadRequestException("bad key '$key': want ${DERIVED_KEY.pattern}")
    if (region != null && (region.size != 4 || region.any { it.isNaN() || it < 0.0 || it > 1.0 })) throw BadRequestException("region must be [x, y, w, h], each 0..1")
    return db.tx { c ->
      val i = c.select("SELECT id, photo_id, version_id, transform FROM transform_intents WHERE token = ? FOR UPDATE", listOf(intentToken)) { rs ->
        object { val id = rs.getLong(1); val photoId = rs.getLong(2); val versionId = rs.getLong(3); val transform = rs.getString(4) }
      }.firstOrNull() ?: throw NotFoundException("no intent '$intentToken'")
      val photoToken = c.select("SELECT token FROM photos WHERE id = ? AND deleted_at_ms IS NULL", listOf(i.photoId)) { it.getString(1) }.firstOrNull()
        ?: throw NotFoundException("the photo of intent '$intentToken' is gone")
      val id = lineage.putDerived(c, i.photoId, i.versionId, i.transform, key, blob, region?.let(json::write), data?.let(json::write), i.id)
      derived(c, photoToken, "d.id = ?", listOf(id)).first()
    }
  }

  private fun derived(c: Connection, photoToken: String, where: String, args: List<Any?>): List<DerivedDto> =
    c.select("SELECT d.*, v.token AS version_token FROM photo_derived d LEFT JOIN photo_versions v ON v.id = d.version_id WHERE $where ORDER BY d.transform, d.id", args) { rs ->
      val t = rs.getString("token")
      val pin = "derived=$t&v=${rs.getString("sha256").take(10)}"
      DerivedDto(
        token = t,
        version = rs.getString("version_token"),
        transform = rs.getString("transform"),
        key = rs.getString("k"),
        region = rs.getString("region")?.let { (json.parse(it) as? List<*>)?.mapNotNull { n -> (n as? Number)?.toDouble() } },
        data = rs.getString("data")?.let(json::parse),
        sha256 = rs.getString("sha256"),
        content_type = rs.getString("content_type"),
        bytes = rs.getLong("bytes"),
        width = rs.intOrNull("width"),
        height = rs.intOrNull("height"),
        url = "/blobs/$photoToken?$pin",
        thumb_url = "/blobs/$photoToken?$pin&size=thumb",
        preview_url = "/blobs/$photoToken?$pin&size=preview",
        created_at = iso(rs.getLong("created_at_ms")),
      )
    }

  fun history(photoToken: String): PhotoHistory = db.tx { c ->
    val (pid, _) = photos.idOf(c, photoToken)
    val current = lineage.currentVersion(c, pid)
    val tokens = c.select("SELECT id, token FROM photo_versions WHERE photo_id = ?", listOf(pid)) { it.getLong(1) to it.getString(2) }.toMap()
    val versions = c.select("SELECT * FROM photo_versions WHERE photo_id = ? ORDER BY id", listOf(pid)) { rs ->
      val t = rs.getString("token")
      VersionDto(
        token = t,
        parent = rs.longOrNull("parent_version_id")?.let(tokens::get),
        transform = rs.getString("transform"),
        sha256 = rs.getString("sha256"),
        content_type = rs.getString("content_type"),
        bytes = rs.getLong("bytes"),
        width = rs.intOrNull("width"),
        height = rs.intOrNull("height"),
        current = rs.getLong("id") == current,
        url = "/blobs/$photoToken?version=$t",
        thumb_url = "/blobs/$photoToken?version=$t&size=thumb",
        preview_url = "/blobs/$photoToken?version=$t&size=preview",
        created_at = iso(rs.getLong("created_at_ms")),
      )
    }
    PhotoHistory(photoToken, tokens[current], versions, intents(c, "i.photo_id = ? ORDER BY i.id", listOf(pid)), derived(c, photoToken, "d.photo_id = ?", listOf(pid)))
  }

  /** Step back (or sideways) in the version tree. Nothing is deleted; "current" just moves. */
  fun setCurrent(photoToken: String, versionToken: String): PhotoDto {
    db.tx { c ->
      val (pid, _) = photos.idOf(c, photoToken)
      val vid = c.select("SELECT id FROM photo_versions WHERE photo_id = ? AND token = ?", listOf(pid, versionToken)) { it.getLong(1) }.firstOrNull()
        ?: throw NotFoundException("no version '$versionToken' of photo '$photoToken'")
      lineage.setCurrent(c, pid, vid)
    }
    return photos.get(photoToken)
  }

  /** [vaultId] filters by where the photo lives now; intents of purged photos belong to no vault. */
  fun intentFeed(after: Long, limit: Int, shard: Int?, shardCount: Int?, vaultId: Long?, transform: String?): List<IntentDto> = db.tx { c ->
    val (cond, shardArgs) = shardCond("i", shard, shardCount)
    val args = mutableListOf<Any?>(after)
    args.addAll(shardArgs)
    var t = ""
    if (vaultId != null) { t += " AND c.vault_id = ?"; args += vaultId }
    if (transform != null) { t += " AND i.transform = ?"; args += transform }
    intents(c, "i.feed_sync_id > ? AND i.shard >= 0 $cond $t ORDER BY i.feed_sync_id LIMIT ?", args + limit)
  }

  fun resultFeed(after: Long, limit: Int, shard: Int?, shardCount: Int?, vaultId: Long?, transform: String?): List<ResultDto> = db.tx { c ->
    val (cond, shardArgs) = shardCond("r", shard, shardCount)
    val args = mutableListOf<Any?>(after)
    args.addAll(shardArgs)
    var t = ""
    if (vaultId != null) { t += " AND p.collection_id IN (SELECT id FROM collections WHERE vault_id = ?)"; args += vaultId }
    if (transform != null) { t += " AND r.transform = ?"; args += transform }
    results(c, "r.feed_sync_id > ? AND r.shard >= 0 $cond $t", args + limit, "ORDER BY r.feed_sync_id LIMIT ?").map { it.second }
  }
}

// ---------------------------------------------------------------------------------------------
// Where does this photo belong?
// ---------------------------------------------------------------------------------------------

data class ActionSuggestion(val action: String, val p: Double)

/** [actions]: the collection's verbs ranked for this photo; null when it has none. */
data class Suggestion(val collection: String, val p: Double, val actions: List<ActionSuggestion>? = null)
data class InboxItem(val photo: PhotoDto, val suggestions: List<Suggestion>, val features: Map<String, String>)

/**
 * P(collection | photo) by naive Bayes over how photos have actually been filed so far. Each
 * feature is categorical and cheap:
 *
 *   barcode   yes / no
 *   hour      local hour (config `timezone`) in 3h buckets: "breakfast vs. office hours"
 *   weekend   yes / no
 *   shape     portrait / landscape / square
 *   source    meta.source (ios / web / cli / …)
 *   prev      the collection of the nearest earlier photo within 10 minutes, or "none" — bursts
 *             go to the same place, so filing one photo of a burst sharpens the rest
 *
 * Counts get add-one smoothing; the prior is the collection's share of all filed photos. The
 * inbox itself and trashed photos are never training data. With nothing filed yet, every
 * collection is equally likely. Each vault is its own model: its collections are the classes and
 * only its photos are evidence.
 */
@Singleton
class Suggester @Inject constructor(
  private val db: Db,
  private val config: SnapzConfig,
  private val json: Json,
) {
  private class Row(val id: Long, val collection: String, val takenMs: Long, val features: MutableMap<String, String>, val action: String?)

  /** Naive Bayes with add-one smoothing over categorical features. */
  private class Model(train: List<Pair<String, Map<String, String>>>, private val classes: List<String>) {
    private val n = train.size
    private val perClass = train.groupingBy { it.first }.eachCount()
    private val counts = HashMap<Triple<String, String, String>, Int>() // (class, feature, value) -> n
    private val values = HashMap<String, MutableSet<String>>()          // feature -> distinct values seen

    init {
      for ((k, fs) in train) for ((f, v) in fs) {
        counts.merge(Triple(k, f, v), 1, Int::plus)
        values.getOrPut(f) { mutableSetOf() }.add(v)
      }
    }

    /** (class, probability), most likely first. */
    fun rank(features: Map<String, String>): List<Pair<String, Double>> {
      val logp = classes.associateWith { k ->
        val nk = perClass[k] ?: 0
        var lp = ln((nk + 1.0) / (n + classes.size))
        for ((f, v) in features) {
          val distinct = (values[f]?.size ?: 0) + if (values[f]?.contains(v) == true) 0 else 1
          lp += ln(((counts[Triple(k, f, v)] ?: 0) + 1.0) / (nk + distinct))
        }
        lp
      }
      val max = logp.values.max()
      val z = logp.values.sumOf { Math.exp(it - max) }
      return logp.map { (k, lp) -> k to Math.round(Math.exp(lp - max) / z * 1000) / 1000.0 }.sortedWith(compareByDescending<Pair<String, Double>> { it.second }.thenBy { it.first })
    }
  }

  private fun shape(w: Int?, h: Int?) = when {
    w == null || h == null -> "unknown"
    w > h * 1.1 -> "landscape"
    h > w * 1.1 -> "portrait"
    else -> "square"
  }

  private val zone = java.time.ZoneId.of(config.snapz.timezone)

  private fun load(c: Connection, vaultId: Long): List<Row> = c.select(
    """
    SELECT p.id, c.slug, p.taken_at_ms, p.barcodes, p.width, p.height, p.meta
    FROM photos p JOIN collections c ON c.id = p.collection_id
    WHERE c.vault_id = ? AND p.deleted_at_ms IS NULL AND c.deleted_at_ms IS NULL ORDER BY p.taken_at_ms, p.id
    """.trimIndent(),
    listOf(vaultId),
  ) { rs ->
    val t = rs.getLong("taken_at_ms")
    val at = Instant.ofEpochMilli(t).atZone(zone)
    val meta = try { json.parseObject(rs.getString("meta")) } catch (e: Exception) { mapOf() }
    Row(
      rs.getLong("id"), rs.getString("slug"), t,
      mutableMapOf(
        "barcode" to if (rs.getString("barcodes") != null) "yes" else "no",
        "hour" to "h%02d".format(at.hour / 3 * 3),
        "weekend" to if (at.dayOfWeek.value >= 6) "yes" else "no",
        "shape" to shape(rs.intOrNull("width"), rs.intOrNull("height")),
        "source" to (meta["source"] as? String ?: "unknown"),
      ),
      meta["action"] as? String,
    )
  }

  /**
   * Ranked destinations within [vaultId] for each requested photo id (all of its inbox photos when
   * null). A destination with an action set also ranks its verbs, by the same model trained on
   * how photos in that collection were filed.
   */
  fun suggest(c: Connection, vaultId: Long, photoIds: Set<Long>?): Map<Long, Pair<List<Suggestion>, Map<String, String>>> {
    val inbox = config.snapz.inbox_slug
    val rows = load(c, vaultId)
    // prev: nearest earlier *filed* photo within the window.
    var lastFiled: Row? = null
    for (r in rows) {
      r.features["prev"] = lastFiled?.takeIf { r.takenMs - it.takenMs <= BURST_MS }?.collection ?: "none"
      if (r.collection != inbox) lastFiled = r
    }
    val train = rows.filter { it.collection != inbox }
    val classes = c.select("SELECT slug, actions FROM collections WHERE vault_id = ? AND deleted_at_ms IS NULL AND slug <> ? ORDER BY slug", listOf(vaultId, inbox)) {
      it.getString(1) to it.getString(2)
    }
    if (classes.isEmpty()) return mapOf()
    val model = Model(train.map { it.collection to it.features }, classes.map { it.first })
    val actionModels = classes.mapNotNull { (slug, text) ->
      val names = (text?.let { runCatching { json.parse(it) as? List<*> }.getOrNull() }).orEmpty().mapNotNull { (it as? Map<*, *>)?.get("name")?.toString() }
      if (names.isEmpty()) null else slug to Model(train.filter { it.collection == slug && it.action in names }.map { it.action!! to it.features }, names)
    }.toMap()
    val targets = rows.filter { if (photoIds != null) it.id in photoIds else it.collection == inbox }
    return targets.associate { r ->
      r.id to (model.rank(r.features).map { (k, p) -> Suggestion(k, p, actionModels[k]?.rank(r.features)?.map { ActionSuggestion(it.first, it.second) }) } to r.features.toMap())
    }
  }

  companion object {
    const val BURST_MS = 10 * 60 * 1000L
  }
}

// ---------------------------------------------------------------------------------------------
// Built-in transforms, run in-process.
// ---------------------------------------------------------------------------------------------

class TransformOutcome(
  val status: String = "ok",
  val data: Any? = null,
  val metaPatch: Map<String, Any?>? = null,
  val image: ByteArray? = null,
  val makeCurrent: Boolean = true,
  val derived: List<DerivedOut> = listOf(),
)

class DerivedOut(val key: String, val image: ByteArray, val region: List<Double>? = null, val data: Any? = null)

class Builtin(val name: String, val kind: String, val description: String, val run: (IntentDto, PhotoDto) -> TransformOutcome)

@Singleton
class Builtins @Inject constructor(
  private val db: Db,
  private val blobs: BlobStore,
  private val photos: PhotoStore,
  private val suggester: Suggester,
) {
  val all: List<Builtin> = listOf(
    Builtin("suggest-collection", "extract", "Ranks collections for a photo by naive Bayes over how past photos were filed (barcode, hour, weekend, shape, source, burst). Feeds inbox triage.") { _, photo ->
      val (suggestions, features) = db.tx { c ->
        val id = photos.idOf(c, photo.token).first
        photos.vaultIdOf(c, id)?.let { suggester.suggest(c, it, setOf(id)) }.orEmpty()
      }.values.firstOrNull() ?: (listOf<Suggestion>() to mapOf())
      TransformOutcome(data = mapOf("suggestions" to suggestions.map { mapOf("collection" to it.collection, "p" to it.p) }, "features" to features))
    },
    Builtin("barcodes", "extract", "Decodes barcodes server-side (ZXing) and merges them into meta.barcodes with boxes. For uploads that didn't come through the phone's decoder.") { intent, photo ->
      val img = blobs.readUpright(inputSha(intent, photo), 2400) ?: return@Builtin TransformOutcome("skipped", mapOf("reason" to "format not decodable server-side"))
      val found = decodeBarcodes(img)
      val known = (photo.meta["barcodes"] as? List<*>).orEmpty()
      val knownValues = known.mapNotNull { (it as? Map<*, *>)?.get("value")?.toString() ?: it as? String }.toSet()
      val fresh = found.filter { it["value"] !in knownValues }
      TransformOutcome(data = mapOf("barcodes" to found), metaPatch = if (fresh.isEmpty()) null else mapOf("barcodes" to known + fresh))
    },
    Builtin("upright-2k", "rewrite", "Bakes the EXIF rotation into the pixels and caps the long side at 2048px (JPEG). Geometry-preserving, so it becomes the current version.") { intent, photo ->
      val img = blobs.readUpright(inputSha(intent, photo), 2048) ?: return@Builtin TransformOutcome("skipped", mapOf("reason" to "format not decodable server-side"))
      val scale = minOf(1.0, 2048.0 / maxOf(img.width, img.height))
      TransformOutcome(image = blobs.encodeJpeg(scaled(img, scale)), data = mapOf("width" to (img.width * scale).toInt(), "height" to (img.height * scale).toInt()))
    },
    Builtin("crop-detections", "derive", "Crops to the union of the detected boxes (meta.barcodes[].box) plus a margin, as a derived image of the photo.") { intent, photo ->
      val boxes = (photo.meta["barcodes"] as? List<*>).orEmpty().mapNotNull { ((it as? Map<*, *>)?.get("box") as? List<*>)?.mapNotNull { n -> (n as? Number)?.toDouble() }?.takeIf { b -> b.size == 4 } }
      if (boxes.isEmpty()) return@Builtin TransformOutcome("skipped", mapOf("reason" to "no detection boxes"))
      val margin = ((intent.params?.get("margin") as? Number)?.toDouble() ?: 0.35)
      val img = blobs.readUpright(inputSha(intent, photo), 4096) ?: return@Builtin TransformOutcome("skipped", mapOf("reason" to "format not decodable server-side"))
      val x0 = boxes.minOf { it[0] }; val y0 = boxes.minOf { it[1] }
      val x1 = boxes.maxOf { it[0] + it[2] }; val y1 = boxes.maxOf { it[1] + it[3] }
      val pad = maxOf(x1 - x0, y1 - y0) * margin
      val cx0 = ((x0 - pad).coerceIn(0.0, 1.0) * img.width).toInt(); val cy0 = ((y0 - pad).coerceIn(0.0, 1.0) * img.height).toInt()
      val cx1 = ((x1 + pad).coerceIn(0.0, 1.0) * img.width).toInt(); val cy1 = ((y1 + pad).coerceIn(0.0, 1.0) * img.height).toInt()
      if (cx1 - cx0 < 8 || cy1 - cy0 < 8) return@Builtin TransformOutcome("skipped", mapOf("reason" to "crop too small"))
      val crop = BufferedImage(cx1 - cx0, cy1 - cy0, BufferedImage.TYPE_INT_RGB)
      crop.createGraphics().apply { drawImage(img, -cx0, -cy0, null); dispose() }
      val region = listOf(cx0.toDouble() / img.width, cy0.toDouble() / img.height, (cx1 - cx0).toDouble() / img.width, (cy1 - cy0).toDouble() / img.height)
      TransformOutcome(derived = listOf(DerivedOut("detections", blobs.encodeJpeg(crop), region)), data = mapOf("crop" to region))
    },
  )

  val byName = all.associateBy { it.name }

  /** The blob the intent was issued against, not whatever is current now. */
  private fun inputSha(intent: IntentDto, photo: PhotoDto): String =
    intent.version?.let { v -> runCatching { photos.blobRef(photo.token, v).first }.getOrNull() } ?: photo.sha256

  private fun scaled(img: BufferedImage, scale: Double): BufferedImage {
    if (scale >= 1.0) return img
    val out = BufferedImage(maxOf(1, (img.width * scale).toInt()), maxOf(1, (img.height * scale).toInt()), BufferedImage.TYPE_INT_RGB)
    out.createGraphics().apply {
      setRenderingHint(java.awt.RenderingHints.KEY_INTERPOLATION, java.awt.RenderingHints.VALUE_INTERPOLATION_BILINEAR)
      drawImage(img, 0, 0, out.width, out.height, null)
      dispose()
    }
    return out
  }

  companion object {
    private val FORMATS = mapOf(
      BarcodeFormat.EAN_13 to "ean13", BarcodeFormat.UPC_A to "ean13", BarcodeFormat.EAN_8 to "ean8", BarcodeFormat.UPC_E to "upce",
      BarcodeFormat.CODE_128 to "code128", BarcodeFormat.CODE_39 to "code39", BarcodeFormat.ITF to "itf14", BarcodeFormat.QR_CODE to "qr",
      BarcodeFormat.DATA_MATRIX to "datamatrix", BarcodeFormat.PDF_417 to "pdf417", BarcodeFormat.AZTEC to "aztec",
    )

    /** Vertical run of "dark at either end of the scan line" around row [y]: the bars' top and bottom. */
    private fun barExtent(img: BufferedImage, xl: Int, xr: Int, y: Int): Pair<Int, Int> {
      fun dark(x: Int, yy: Int): Boolean = (-3..3).any { dx ->
        val xx = (x + dx).coerceIn(0, img.width - 1)
        val rgb = img.getRGB(xx, yy)
        ((rgb shr 16 and 0xff) * 299 + (rgb shr 8 and 0xff) * 587 + (rgb and 0xff) * 114) / 1000 < 110
      }
      fun barRow(yy: Int) = dark(xl, yy) || dark(xr, yy)
      var top = y.coerceIn(0, img.height - 1)
      var bottom = top
      var miss = 0
      while (top > 0 && miss < 3) { top--; miss = if (barRow(top)) 0 else miss + 1 }
      top += miss
      miss = 0
      while (bottom < img.height - 1 && miss < 3) { bottom++; miss = if (barRow(bottom)) 0 else miss + 1 }
      bottom -= miss
      // Nothing dark found either way (blurry, low contrast): fall back to a nominal band.
      return if (bottom - top < 6) (y - (xr - xl) / 6).coerceAtLeast(0) to (y + (xr - xl) / 6).coerceAtMost(img.height - 1) else top to bottom
    }

    /** [{symbology, value, box, source: "server"}], boxes as fractions of [img], origin top-left. */
    fun decodeBarcodes(img: BufferedImage): List<Map<String, Any?>> {
      val hints = mapOf(DecodeHintType.TRY_HARDER to true, DecodeHintType.POSSIBLE_FORMATS to FORMATS.keys.toList())
      val results = try {
        GenericMultipleBarcodeReader(MultiFormatReader()).decodeMultiple(BinaryBitmap(HybridBinarizer(BufferedImageLuminanceSource(img))), hints)
      } catch (e: com.google.zxing.NotFoundException) {
        arrayOf()
      }
      return results.mapNotNull { r ->
        val name = FORMATS[r.barcodeFormat] ?: return@mapNotNull null
        // Same canonical form the phone uses: UPC-A as 13-digit EAN with a leading zero.
        val value = if (r.barcodeFormat == BarcodeFormat.UPC_A) "0" + r.text else r.text
        val pts = r.resultPoints.orEmpty().filterNotNull()
        val box = if (pts.isEmpty()) null else {
          var x0 = pts.minOf { it.x }; var x1 = pts.maxOf { it.x }
          var y0 = pts.minOf { it.y }; var y1 = pts.maxOf { it.y }
          if (y1 - y0 < (x1 - x0) * 0.1f) {
            // 1D readers report the two ends of the one scan line that decoded, not the symbol's
            // height. The outer guard bars run the full height: follow them up and down.
            val (top, bottom) = barExtent(img, x0.toInt(), x1.toInt(), ((y0 + y1) / 2).toInt())
            y0 = top.toFloat(); y1 = bottom.toFloat()
          } else if (x1 - x0 < (y1 - y0) * 0.1f) {
            x0 -= (y1 - y0) * 0.175f; x1 += (y1 - y0) * 0.175f // rotated 1D code: no cheap extent, pad
          }
          listOf(x0 / img.width, y0 / img.height, (x1 - x0) / img.width, (y1 - y0) / img.height).map { Math.round(it.toDouble().coerceIn(0.0, 1.0) * 10000) / 10000.0 }
        }
        mapOf("symbology" to name, "value" to value, "box" to box, "source" to "server")
      }.distinctBy { it["value"] }
    }
  }
}

/** Seeds the library (and the default vault, and inboxes), then works off pending intents for built-in transforms. */
@Singleton
class TransformRunner @Inject constructor(
  private val store: TransformStore,
  private val builtins: Builtins,
  private val photos: PhotoStore,
  private val vaults: VaultStore,
  private val blobs: BlobStore,
  private val config: SnapzConfig,
) : AbstractIdleService() {
  private lateinit var executor: ScheduledExecutorService

  override fun startUp() {
    seed()
    val period = config.snapz.transform_interval_ms
    executor = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "transform-runner").apply { isDaemon = true } }
    executor.scheduleWithFixedDelay({
      try {
        runPending()
      } catch (e: Exception) {
        logger.error(e) { "transform run failed; will retry" }
      }
    }, period, period, TimeUnit.MILLISECONDS)
  }

  override fun shutDown() {
    executor.shutdownNow()
  }

  fun seed() {
    builtins.all.forEach { store.register(it.name, it.kind, it.description, builtin = true) }
    vaults.seed()
  }

  /** Runs every pending built-in intent, including ones queued by the results it writes. */
  @Synchronized
  fun runPending(): Int {
    var total = 0
    while (true) {
      val batch = store.pending(null, builtinOnly = true, limit = 50)
      if (batch.isEmpty()) return total
      for (intent in batch) {
        runOne(intent)
        total++
      }
    }
  }

  private fun runOne(intent: IntentDto) {
    val builtin = builtins.byName[intent.transform]
    val photo = intent.photo?.let { runCatching { photos.get(it, includeDeleted = false) }.getOrNull() }
    if (builtin == null || photo == null) {
      store.addResult(intent.token, "skipped", mapOf("reason" to if (photo == null) "photo is gone" else "no implementation"), null, null, WORKER)
      return
    }
    try {
      val out = builtin.run(intent, photo)
      for (d in out.derived) store.addDerived(intent.token, d.key, blobs.put(d.image), d.region, d.data)
      store.addResult(intent.token, out.status, out.data, out.metaPatch, null, WORKER, out.image?.let(blobs::put), out.makeCurrent)
    } catch (e: Exception) {
      logger.warn(e) { "transform ${intent.transform} failed on ${photo.token}" }
      store.addResult(intent.token, "error", null, null, e.toString(), WORKER)
    }
  }

  companion object {
    const val WORKER = "builtin"
    private val logger = getLogger<TransformRunner>()
  }
}
