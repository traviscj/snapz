package tcj.snapz

import misk.ServiceModule
import misk.inject.KAbstractModule
import misk.jdbc.JdbcModule
import misk.jdbc.SchemaMigratorService
import misk.security.authz.AccessAnnotationEntry
import misk.security.authz.AccessControlModule
import misk.security.authz.MiskCallerAuthenticator
import misk.logging.getLogger
import misk.web.NetworkInterceptor
import misk.web.WebActionModule
import misk.web.dashboard.AdminDashboardAccess
import misk.web.dashboard.BaseDashboardModule
import misk.web.metadata.all.AllMetadataModule
import misk.web.metadata.config.ConfigDashboardTabModule
import misk.web.metadata.database.DatabaseQueryMetadata
import misk.web.metadata.guice.GuiceDashboardTabModule
import misk.web.metadata.servicegraph.ServiceGraphDashboardTabModule
import misk.web.metadata.webaction.WebActionsMetadata
import misk.web.metadata.webaction.WebActionsMetadataProvider
import misk.web.v2.DashboardLayoutConfig
import misk.web.v2.NavbarModule
import misk.web.metadata.all.AllMetadataAccess
import tcj.feedz.FeedzAccess
import tcj.feedz.FeedzConfig
import tcj.feedz.FeedzDashboardTabModule
import tcj.feedz.FeedzModule

/** Everything except deployment + web server wiring, which differ between app and tests. */
class SnapzModule(private val config: SnapzConfig) : KAbstractModule() {
  override fun configure() {
    // A deployment that would hand out a master key does not start; the rest is said loudly.
    val findings = Posture.check(config)
    findings.filter { !it.fatal }.forEach { logger.warn { "posture: ${it.message}" } }
    findings.filter { it.fatal }.let { fatal ->
      check(fatal.isEmpty()) { "refusing to start: " + fatal.joinToString("; ") { it.message } }
    }
    config.snapz.metrics_port?.let { port ->
      install(misk.metrics.backends.prometheus.PrometheusMetricsServiceModule(misk.metrics.backends.prometheus.PrometheusConfig(hostname = "127.0.0.1", http_port = port)))
    }
    // First, so a banned address costs nothing further. Inert without credentials in the config.
    install(tcj.crowdsec.CrowdsecModule(config.snapz.crowdsec ?: tcj.crowdsec.CrowdsecConfig()))
    multibind<NetworkInterceptor.Factory>().to<SecurityHeaders>()
    multibind<NetworkInterceptor.Factory>().to<RateLimitInterceptor>()
    multibind<NetworkInterceptor.Factory>().to<DashboardGate>()

    // misk's own dashboard at /_admin/ (service status, config with secrets redacted, web actions,
    // guice, service graph): for holders of the admin capability only, same as snapz's admin routes.
    // Assembled tab by tab rather than with AdminDashboardModule, which also brings two tabs that
    // cannot work here: "Web Actions" (its bundle asks for an endpoint this misk no longer has) and
    // "Database" (a misk-web build that is not shipped; its beta sibling is an empty page). Web
    // actions are under Metadata instead, which is also what the Config link opens. Turbo is off
    // because the service graph's d3 is only loaded by a full page load.
    install(BaseDashboardModule(isDevelopment = false, DashboardLayoutConfig(enableTurbo = false)))
    install(NavbarModule())
    install(ConfigDashboardTabModule(isDevelopment = false))
    install(GuiceDashboardTabModule())
    install(ServiceGraphDashboardTabModule())
    install(AllMetadataModule())
    bind<WebActionsMetadata>().toProvider(WebActionsMetadataProvider())
    newMultibinder<DatabaseQueryMetadata>()
    multibind<AccessAnnotationEntry>().toInstance(AccessAnnotationEntry<AdminDashboardAccess>(capabilities = listOf(ADMIN)))
    multibind<AccessAnnotationEntry>().toInstance(AccessAnnotationEntry<AllMetadataAccess>(capabilities = listOf(ADMIN)))

    // Without this, @Authenticated is decorative: misk only enforces it via AccessInterceptor.
    install(AccessControlModule())
    multibind<MiskCallerAuthenticator>().to<SnapzAuthenticator>()

    install(JdbcModule(SnapzDb::class, config.data_source))
    // Feeds: publisher, cursors, /_feeds/status and the operator endpoints come from misk-feedz. The
    // fetch endpoint is snapz's own (FeedActions), since a feed here is scoped by the caller's vault.
    install(
      FeedzModule(
        SnapzDb::class,
        FeedzConfig(tick_ms = config.snapz.feed_publish_interval_ms, fetch_endpoint = false, admin_page = false),
        read = FeedzAccess(capabilities = listOf(USER)),
        admin = FeedzAccess(capabilities = listOf(ADMIN)),
      ),
    )
    install(FeedzDashboardTabModule())   // /_admin/feedz/, a tab of the dashboard above
    install(SnapzFeedsModule())
    install(ServiceModule<TransformRunner>().dependsOn<SchemaMigratorService>(SnapzDb::class))

    // Nightly housekeeping (Housekeeping.kt), with a tab at /_admin/cron/ (CronModule brings it) to see and run it. One
    // instance, so the "lease" that decides which node runs a job is always ours.
    install(misk.clustering.fake.lease.FakeLeaseModule())
    // (misk's ActiveClusterWeightModule would say the same, but its class cannot be injected.)
    bind<misk.clustering.weights.ClusterWeightProvider>().toInstance(object : misk.clustering.weights.ClusterWeightProvider { override fun get() = 100 })
    install(misk.cron.CronModule(java.time.ZoneId.of(config.snapz.timezone)))
    install(misk.cron.CronEntryModule.create<DeadCredentialsCron>())
    install(misk.cron.CronEntryModule.create<TrashPurgeCron>())
    install(misk.cron.CronEntryModule.create<TrashWarningCron>())
    install(misk.cron.CronEntryModule.create<RateLimitPruneCron>())

    // Buckets live in the database (v031), so a restart does not hand everyone a fresh budget.
    // The limiter counts into a micrometer registry; misk's metrics are Prometheus simpleclient, so
    // nothing binds one. This one is not exported: the limiter's own counters are not on /metrics.
    bind<io.micrometer.core.instrument.MeterRegistry>().toInstance(io.micrometer.core.instrument.simple.SimpleMeterRegistry())
    install(misk.ratelimiting.bucket4j.mysql.MySQLBucket4jRateLimiterModule(SnapzDb::class, "rate_limit_buckets", "id", "state"))

    install(WebActionModule.create<WebUiAction>())
    install(WebActionModule.create<LoginAction>())
    install(WebActionModule.create<CallbackAction>())
    install(WebActionModule.create<DeviceTokenAction>())
    install(WebActionModule.create<TokenLoginAction>())
    install(WebActionModule.create<LogoutAction>())
    install(WebActionModule.create<AuthInfoAction>())
    install(WebActionModule.create<MeAction>())
    install(WebActionModule.create<VaultActions>())
    install(WebActionModule.create<InviteActions>())
    install(WebActionModule.create<CollectionActions>())
    install(WebActionModule.create<PhotoActions>())
    install(WebActionModule.create<BlobAction>())
    install(WebActionModule.create<RecordActions>())
    install(WebActionModule.create<FeedActions>())
    install(WebActionModule.create<ReplicaActions>())
    install(WebActionModule.create<TokenActions>())
    install(WebActionModule.create<InfoAction>())
    install(WebActionModule.create<TransformActions>())
    install(WebActionModule.create<InboxAction>())
  }
}

private val logger = getLogger<SnapzModule>()
