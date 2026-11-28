package com.jamboplus.player

import android.content.Context
import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.datasource.okhttp.OkHttpDataSource
import okhttp3.OkHttpClient
import java.io.File
import java.util.concurrent.TimeUnit

/** OkHttp stack with disk cache so playback stores >15 segments and drops old segments in FIFO/LRU fashion. */
@OptIn(UnstableApi::class)
object StreamHttpClient {
    private const val CONNECT_TIMEOUT_SEC = 20L
    private const val READ_TIMEOUT_SEC = 30L
    private const val WRITE_TIMEOUT_SEC = 20L
    private const val MAX_CACHE_SIZE = 150L * 1024L * 1024L // 150MB media cache

    private var simpleCache: SimpleCache? = null

    val okHttpClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(CONNECT_TIMEOUT_SEC, TimeUnit.SECONDS)
            .readTimeout(READ_TIMEOUT_SEC, TimeUnit.SECONDS)
            .writeTimeout(WRITE_TIMEOUT_SEC, TimeUnit.SECONDS)
            .retryOnConnectionFailure(true)
            .followRedirects(true)
            .followSslRedirects(true)
            .build()
    }

    /**
     * Client tuned by the backend player policy (`network` section). Shares the
     * connection pool with the default client, so it is cheap to build per open.
     */
    fun clientFor(connectSec: Long, readSec: Long, writeSec: Long, maxPerHost: Int): OkHttpClient {
        val dispatcher = okhttp3.Dispatcher().apply {
            maxRequestsPerHost = maxPerHost.coerceIn(2, 32)
            maxRequests = (maxPerHost * 4).coerceAtLeast(64)
        }
        return okHttpClient.newBuilder()
            .connectTimeout(connectSec.coerceIn(3, 60), TimeUnit.SECONDS)
            .readTimeout(readSec.coerceIn(3, 120), TimeUnit.SECONDS)
            .writeTimeout(writeSec.coerceIn(3, 120), TimeUnit.SECONDS)
            .dispatcher(dispatcher)
            .build()
    }

    @Synchronized
    fun getCache(context: Context): SimpleCache {
        val existing = simpleCache
        if (existing != null) return existing
        val cacheDir = File(context.cacheDir, "exoplayer_media_cache")
        val evictor = LeastRecentlyUsedCacheEvictor(MAX_CACHE_SIZE)
        val databaseProvider = StandaloneDatabaseProvider(context)
        val cache = SimpleCache(cacheDir, evictor, databaseProvider)
        simpleCache = cache
        return cache
    }

    fun dataSourceFactory(
        headers: Map<String, String>,
        client: OkHttpClient = okHttpClient,
    ): HttpDataSource.Factory {
        val userAgent = headers.entries
            .firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }
            ?.value
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: PlaybackHttpHeaders.USER_AGENT
        return OkHttpDataSource.Factory(client)
            .setUserAgent(userAgent)
            .setDefaultRequestProperties(headers)
    }

    fun cachedDataSourceFactory(
        context: Context,
        headers: Map<String, String>,
        client: OkHttpClient = okHttpClient,
    ): DataSource.Factory {
        val httpFactory = dataSourceFactory(headers, client)
        val cache = getCache(context)
        val cacheDataSourceFactory = CacheDataSource.Factory()
            .setCache(cache)
            .setUpstreamDataSourceFactory(httpFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

        return DataSource.Factory {
            val cacheSource = cacheDataSourceFactory.createDataSource()
            val upstreamSource = httpFactory.createDataSource()

            object : DataSource {
                private var activeSource: DataSource = upstreamSource

                override fun addTransferListener(transferListener: TransferListener) {
                    cacheSource.addTransferListener(transferListener)
                    upstreamSource.addTransferListener(transferListener)
                }

                override fun open(dataSpec: DataSpec): Long {
                    val uriStr = dataSpec.uri.toString().lowercase()
                    val path = dataSpec.uri.path?.lowercase().orEmpty()
                    // Never cache live playlists or manifests — must be fetched live from server
                    val isPlaylistOrManifest = uriStr.contains(".m3u8") ||
                        uriStr.contains(".mpd") ||
                        uriStr.contains("/live/") ||
                        uriStr.contains("playlist") ||
                        uriStr.contains("manifest") ||
                        path.endsWith(".m3u8") ||
                        path.endsWith(".m3u") ||
                        path.endsWith(".mpd")

                    activeSource = if (isPlaylistOrManifest) {
                        upstreamSource
                    } else {
                        cacheSource
                    }
                    return activeSource.open(dataSpec)
                }

                override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                    return activeSource.read(buffer, offset, length)
                }

                override fun getUri(): Uri? {
                    return activeSource.uri
                }

                override fun getResponseHeaders(): Map<String, List<String>> {
                    return activeSource.responseHeaders
                }

                override fun close() {
                    activeSource.close()
                }
            }
        }
    }
}
