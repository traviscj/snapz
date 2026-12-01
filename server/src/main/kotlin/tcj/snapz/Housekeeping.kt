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
 * setting is there, because this is the one job that destroys photos.
 */
@CronPattern("47 3 * * *")
class TrashPurgeCron @Inject constructor(private val store: PhotoStore, private val blobs: BlobStore, private val config: SnapzConfig) : Runnable {
  override fun run() {
    val days = config.snapz.trash_purge_days ?: return
    val (n, orphans) = store.purge(Duration.ofDays(days.toLong()).toMillis())
    orphans.forEach(blobs::delete)
    if (n > 0) logger.info { "housekeeping: purged $n photo(s) trashed more than $days day(s) ago, ${orphans.size} blob(s) freed" }
  }

  companion object {
    private val logger = getLogger<TrashPurgeCron>()
  }
}
