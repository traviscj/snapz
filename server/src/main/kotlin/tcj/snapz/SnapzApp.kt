package tcj.snapz

import com.google.common.util.concurrent.ServiceManager
import com.google.inject.Guice
import kotlin.system.exitProcess
import misk.MiskApplication
import misk.MiskRealServiceModule
import misk.config.ConfigModule
import misk.config.MiskConfig
import misk.environment.DeploymentModule
import misk.jdbc.JdbcModule
import misk.web.MiskWebModule
import wisp.deployment.DEVELOPMENT
import wisp.deployment.Deployment
import wisp.deployment.PRODUCTION

/**
 * `snapz`           the server
 * `snapz migrate`   apply pending schema migrations and exit (what a deploy runs before the swap)
 *
 * Secrets and per-host settings come from the override file named by SNAPZ_CONFIG, layered over
 * snapz-common.yaml. SNAPZ_DEPLOYMENT picks misk's deployment:
 *
 *  - `development` (default): migrations are applied when the server starts. A laptop, or a single
 *    self-hosted instance that just wants to start.
 *  - `production`: the server refuses to start on a schema it does not match, and changes none.
 *    Migrations are their own step (`snapz migrate`), so a bad one fails the deploy, not the server.
 */
fun main(args: Array<String>) {
  val overrides = listOfNotNull(System.getenv("SNAPZ_CONFIG")?.takeIf { it.isNotBlank() }?.let { "filesystem:$it" })
  when (args.firstOrNull()) {
    "migrate" -> exitProcess(migrate(overrides))
    null -> {}
    else -> { System.err.println("usage: snapz [migrate]"); exitProcess(2) }
  }
  val deployment: Deployment = when (val name = System.getenv("SNAPZ_DEPLOYMENT")?.trim()?.lowercase().orEmpty()) {
    "", "development" -> DEVELOPMENT
    "production" -> PRODUCTION
    else -> error("SNAPZ_DEPLOYMENT is 'development' or 'production', not '$name'")
  }
  val config = MiskConfig.load<SnapzConfig>("snapz", deployment, overrides)
  MiskApplication(
    MiskRealServiceModule(),
    MiskWebModule(config.web),
    DeploymentModule(deployment),
    ConfigModule.create("snapz", config),
    SnapzModule(config),
  ).run(arrayOf())
}

/** Only the database services, in the mode where misk's migrator applies what is pending; then out. */
private fun migrate(overrides: List<String>): Int {
  val config = MiskConfig.load<SnapzConfig>("snapz", DEVELOPMENT, overrides)
  val injector = Guice.createInjector(
    MiskRealServiceModule(),
    DeploymentModule(DEVELOPMENT),
    ConfigModule.create("snapz", config),
    JdbcModule(SnapzDb::class, config.data_source),
  )
  val services = injector.getInstance(ServiceManager::class.java)
  return try {
    services.startAsync().awaitHealthy()
    val version = injector.getInstance(Db::class.java).tx { c -> c.select("SELECT MAX(CAST(version AS UNSIGNED)) FROM schema_version") { it.getLong(1) }.first() }
    println("snapz migrate: schema is at v$version")
    0
  } catch (e: Exception) {
    System.err.println("snapz migrate: FAILED: ${e.message ?: e}")
    1
  } finally {
    runCatching { services.stopAsync().awaitStopped(java.time.Duration.ofSeconds(20)) }
  }
}
