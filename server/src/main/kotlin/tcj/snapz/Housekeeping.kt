package tcj.snapz

import java.time.Clock
import java.time.Duration
import javax.inject.Inject
import misk.cron.CronPattern
import misk.logging.getLogger

/**
 * Credentials and invitations that stopped working long ago are only clutter (and, for tokens,
 * hashes of things that were once secrets). Kept [KEEP_DAYS] after they died, for the "who was
 * that?" question, then deleted. Runs nightly, in the server's timezone.
 */
@CronPattern("17 3 * * *")
class DeadCredentialsCron @Inject constructor(private val db: Db, private val clock: Clock) : Runnable {
  override fun run() {
    val cutoff = clock.millis() - Duration.ofDays(KEEP_DAYS).toMillis()
    val (tokens, invites) = db.tx { c ->
      c.exec("DELETE FROM api_tokens WHERE (revoked_at_ms IS NOT NULL AND revoked_at_ms < ?) OR (expires_at_ms IS NOT NULL AND expires_at_ms < ?)", listOf(cutoff, cutoff)) to
        c.exec("DELETE FROM invites WHERE expires_at_ms < ?", listOf(cutoff))
    }
    if (tokens + invites > 0) logger.info { "housekeeping: deleted $tokens dead token(s), $invites dead invitation(s)" }
  }

  companion object {
    const val KEEP_DAYS = 90L
    private val logger = getLogger<DeadCredentialsCron>()
  }
}

/**
 * Empties trash older than `trash_purge_days`, in every vault, and deletes the blobs nothing
 * references any more: the scheduled form of `POST /api/admin/purge`. Does nothing unless the
 * setting is there, because this is the one job that destroys photos. [TrashWarningCron] says what
 * is about to go, the morning before.
 */
@CronPattern("$PURGE_MINUTE $PURGE_HOUR * * *")
class TrashPurgeCron @Inject constructor(private val store: PhotoStore, private val blobs: BlobStore, private val config: SnapzConfig) : Runnable {
  override fun run() = run(config.snapz.trash_purge_days)

  fun run(days: Int?) {
    if (days == null) return
    val (n, orphans) = store.purge(Duration.ofDays(days.toLong()).toMillis())
    orphans.forEach(blobs::delete)
    if (n > 0) logger.info { "housekeeping: purged $n photo(s) trashed more than $days day(s) ago, ${orphans.size} blob(s) freed" }
  }

  companion object {
    private val logger = getLogger<TrashPurgeCron>()
  }
}

const val PURGE_HOUR = 3
const val PURGE_MINUTE = 47

/**
 * The morning before a purge: how many trashed photos the next run will destroy, and from which
 * collections, sent to the operator's phone. Silent when the answer is none, when purging is off,
 * or when there is nowhere to send it.
 */
@CronPattern("0 9 * * *")
class TrashWarningCron @Inject constructor(
  private val store: PhotoStore,
  private val notifier: Notifier,
  private val config: SnapzConfig,
  private val clock: Clock,
) : Runnable {
  override fun run() { run(config.snapz.trash_purge_days) }

  /** Returns the message sent, if any. */
  fun run(days: Int?): String? {
    if (days == null) return null
    val zone = java.time.ZoneId.of(config.snapz.timezone)
    val now = clock.instant().atZone(zone)
    var next = now.withHour(PURGE_HOUR).withMinute(PURGE_MINUTE).withSecond(0).withNano(0)
    if (!next.isAfter(now)) next = next.plusDays(1)
    val doomed = store.trashedBefore(next.toInstant().toEpochMilli() - Duration.ofDays(days.toLong()).toMillis())
    val n = doomed.values.sum()
    if (n == 0) return null
    val day = if (next.toLocalDate() == now.toLocalDate()) "today" else "tomorrow"
    val where = doomed.entries.sortedByDescending { it.value }.joinToString(", ") { "${it.key} ${it.value}" }
    val message = "$n trash item${if (n == 1) "" else "s"} will be purged $day at %02d:%02d ($where). Trashed $days+ days ago; restore to keep.".format(PURGE_HOUR, PURGE_MINUTE)
    notifier.send("snapz trash", message, config.snapz.public_url)
    return message
  }
}

data class PushoverConfig(val token: String, val user: String, val api_url: String = "https://api.pushover.net/1/messages.json")

/** A line to the operator's phone (Pushover). Never throws; without `pushover` in the config it only logs. */
@javax.inject.Singleton
class Notifier @Inject constructor(private val config: SnapzConfig) {
  private val http = java.net.http.HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build()

  fun send(title: String, message: String, url: String? = null): Boolean {
    val p = config.snapz.pushover ?: run { logger.info { "notify (no pushover configured): $title: $message" }; return false }
    val form = listOfNotNull("token" to p.token, "user" to p.user, "title" to title, "message" to message, url?.let { "url" to it })
      .joinToString("&") { (k, v) -> k + "=" + java.net.URLEncoder.encode(v, Charsets.UTF_8) }
    return try {
      val req = java.net.http.HttpRequest.newBuilder(java.net.URI.create(p.api_url)).timeout(Duration.ofSeconds(15))
        .header("Content-Type", "application/x-www-form-urlencoded").POST(java.net.http.HttpRequest.BodyPublishers.ofString(form)).build()
      val res = http.send(req, java.net.http.HttpResponse.BodyHandlers.ofString())
      if (res.statusCode() != 200) logger.warn { "notify: pushover answered ${res.statusCode()}" }
      res.statusCode() == 200
    } catch (e: Exception) {
      logger.warn { "notify: pushover unreachable (${e.message ?: e.javaClass.simpleName})" }
      false
    }
  }

  companion object {
    private val logger = getLogger<Notifier>()
  }
}
