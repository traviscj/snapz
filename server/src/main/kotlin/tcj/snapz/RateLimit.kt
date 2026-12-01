package tcj.snapz

import java.time.Clock
import java.time.Duration
import javax.inject.Inject
import javax.inject.Singleton
import misk.Action
import misk.cron.CronPattern
import misk.logging.getLogger
import misk.web.DispatchMechanism
import misk.web.HttpCall
import misk.web.NetworkChain
import misk.web.NetworkInterceptor
import tcj.crowdsec.ClientAddress
import wisp.ratelimiting.RateLimitConfiguration
import wisp.ratelimiting.RateLimitPruner
import wisp.ratelimiting.RateLimiter

/**
 * Two budgets, each a bucket refilled every minute. A proxy in front can only count per address;
 * these count per credential, which is what one runaway script or one stolen token looks like.
 */
data class RateLimits(
  /** Anything that changes something (uploads, edits, results, cursors), per credential. */
  val writes_per_minute: Long = 600,
  /** Attempts to trade a token or a one-time code for a session, per client address. */
  val logins_per_minute: Long = 20,
)

private class PerMinute(private val bucket: String, private val n: Long) : RateLimitConfiguration {
  override val capacity get() = n
  override val name get() = bucket
  override val refillAmount get() = n
  override val refillPeriod: Duration get() = Duration.ofMinutes(1)
}

/**
 * Over budget is `429` with `Retry-After`. Reads are never counted (a photo grid is hundreds of
 * them). If the limiter itself fails, the request goes through: this protects the service, it is
 * not what keeps anyone out.
 */
@Singleton
class RateLimitInterceptor @Inject constructor(
  private val limiter: RateLimiter,
  private val address: ClientAddress,
  private val clock: Clock,
  config: SnapzConfig,
) : NetworkInterceptor.Factory {
  private val limits = config.snapz.rate_limits
  private val writes = limits?.let { PerMinute("writes", it.writes_per_minute) }
  private val logins = limits?.let { PerMinute("logins", it.logins_per_minute) }

  private val interceptor = object : NetworkInterceptor {
    override fun intercept(chain: NetworkChain) {
      val call = chain.httpCall
      val (key, budget) = bucketFor(call) ?: return chain.proceed(call)
      val verdict = try {
        limiter.consumeToken(key, budget, 1)
      } catch (e: Exception) {
        logger.warn { "rate limiter unavailable (${e.message ?: e.javaClass.simpleName}); letting ${call.url.encodedPath} through" }
        null
      }
      if (verdict == null || verdict.didConsume) return chain.proceed(call)
      val wait = Duration.between(clock.instant(), verdict.resetTime).seconds.coerceIn(1, 60)
      call.statusCode = 429
      call.setResponseHeader("Retry-After", wait.toString())
      call.setResponseHeader("Content-Type", "text/plain;charset=utf-8")
      call.takeResponseBody()?.use { it.writeUtf8("rate limited: ${budget.name} budget of ${budget.capacity}/min is spent, retry in ${wait}s") }
    }
  }

  private fun bucketFor(call: HttpCall): Pair<String, RateLimitConfiguration>? {
    if (writes == null || logins == null) return null
    val path = call.url.encodedPath
    if (path in LOGINS) return "login:${address.of(call)}" to logins
    if (call.dispatchMechanism == DispatchMechanism.GET) return null
    if (!path.startsWith("/api/") && !path.startsWith("/_feeds/")) return null
    // The credential, not the person: all of an operator's scripts share a principal.
    val who = call.presentedToken()?.let { "t:" + sha256Hex(it.toByteArray()).take(32) } ?: "a:${address.of(call)}"
    return "write:$who" to writes
  }

  override fun create(action: Action): NetworkInterceptor = interceptor

  companion object {
    val LOGINS = setOf("/auth/token-login", "/auth/device-token")
    private val logger = getLogger<RateLimitInterceptor>()
  }
}

/** Buckets nobody has drawn from are full again and need not be rows. */
@CronPattern("7 4 * * *")
class RateLimitPruneCron @Inject constructor(private val pruner: RateLimitPruner) : Runnable {
  override fun run() = pruner.prune()
}
