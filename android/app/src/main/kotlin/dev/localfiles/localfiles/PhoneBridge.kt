package dev.localfiles.localfiles

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.NotificationManager
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.media.ThumbnailUtils
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.os.StatFs
import android.os.UserManager
import android.os.storage.StorageManager
import android.provider.MediaStore
import android.provider.MediaStore.Files.FileColumns
import android.provider.Settings
import android.util.Size
import android.webkit.MimeTypeMap
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.text.ParsePosition
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max

/** The Android features that the Dart code needs. */
@SuppressLint("StaticFieldLeak") // The activity clears itself when destroyed.
object PhoneBridge {
    const val NOTIFICATIONS = 1

    /** When a photo was taken, or changed if it does not say. */
    private const val TAKEN =
        "COALESCE(${FileColumns.DATE_TAKEN}, ${FileColumns.DATE_MODIFIED} * 1000)"

    private const val CLONED = "Cloned apps"

    /** Phone makers give the user that runs cloned apps this number. */
    private const val USUAL_CLONE_USER = 999

    var activity: Activity? = null
    private var notificationsResult: MethodChannel.Result? = null
    private val main = Handler(Looper.getMainLooper())
    private val workers = Executors.newFixedThreadPool(4)
    private lateinit var context: Context

    /** The last list of albums by kind, with the state of the index it is from. */
    private val knownAlbums =
        mutableMapOf<String, Pair<Map<String, Pair<String, Long>>, List<Map<String, Any?>>>>()
    private var channel: MethodChannel? = null

    fun attach(applicationContext: Context, engine: FlutterEngine) {
        context = applicationContext
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "localfiles/phone").also {
            it.setMethodCallHandler(::onCall)
        }
    }

    fun stopRequested() {
        channel?.invokeMethod("stopRequested", null)
    }

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "deviceName" -> result.success(deviceName())
            "hasFileAccess" -> result.success(Environment.isExternalStorageManager())
            "askFileAccess" -> {
                openSettings(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
                result.success(null)
            }
            "isBatteryUnrestricted" -> result.success(
                context.getSystemService(PowerManager::class.java)
                    .isIgnoringBatteryOptimizations(context.packageName),
            )
            "askBatteryUnrestricted" -> {
                openSettings(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                result.success(null)
            }
            "hasNotifications" -> result.success(hasNotifications())
            "askNotifications" -> askNotifications(result)
            "openNotificationSettings" -> {
                context.startActivity(
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                result.success(null)
            }
            "roots" -> result.success(roots())
            "space" -> background(result) { space() }
            "startService" -> attempt(result) { ShareService.start(context) }
            "stopService" -> attempt(result) { ShareService.stop(context) }
            "media" -> background(result) {
                media(
                    call.argument<String>("kind")!!,
                    call.argument<String>("album"),
                    call.argument<Boolean>("oldestFirst")!!,
                    call.argument<Number>("from")?.toLong(),
                    call.argument<Int>("offset")!!,
                    call.argument<Int>("limit")!!,
                )
            }
            "albums" -> background(result) { albums(call.argument<String>("kind")!!) }
            "scan" -> scan(call.arguments<List<String>>()!!, result)
            "details" -> background(result) {
                details(File(call.argument<String>("path")!!))
            }
            "thumbnail" -> background(result) {
                thumbnail(File(call.argument<String>("path")!!), call.argument<Int>("size")!!)
            }
            else -> result.notImplemented()
        }
    }

    /** Answers when the photo index has taken in every path. */
    private fun scan(paths: List<String>, result: MethodChannel.Result) {
        if (paths.isEmpty()) {
            result.success(null)
            return
        }
        val left = AtomicInteger(paths.size)
        MediaScannerConnection.scanFile(context, paths.toTypedArray(), null) { _, _ ->
            if (left.decrementAndGet() == 0) main.post { result.success(null) }
        }
    }

    private fun hasNotifications(): Boolean =
        context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()

    private fun askNotifications(result: MethodChannel.Result) {
        val current = activity
        if (hasNotifications() || current == null ||
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
        ) {
            result.success(hasNotifications())
            return
        }
        notificationsAnswered()
        notificationsResult = result
        current.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATIONS)
    }

    fun notificationsAnswered() {
        notificationsResult?.success(hasNotifications())
        notificationsResult = null
    }

    private fun attempt(result: MethodChannel.Result, work: () -> Unit) {
        try {
            work()
            result.success(null)
        } catch (error: Exception) {
            result.error("failed", error.message, null)
        }
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        workers.execute {
            val answer = runCatching(work)
            main.post {
                answer.fold(
                    { result.success(it) },
                    { result.error("failed", it.message, null) },
                )
            }
        }
    }

    private fun deviceName(): String =
        Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)
            ?: Build.MODEL

    private fun openSettings(action: String) {
        val intent = Intent(action, Uri.parse("package:${context.packageName}"))
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun roots(): Map<String, String> {
        val roots = linkedMapOf<String, String>()
        for (volume in context.getSystemService(StorageManager::class.java).storageVolumes) {
            val directory = volume.directory ?: continue
            if (volume.state != Environment.MEDIA_MOUNTED) continue
            val label = if (volume.isPrimary) {
                "Internal storage"
            } else {
                volume.getDescription(context).replace('/', ' ').replace('\\', ' ')
            }
            var name = label
            var number = 2
            while (name in roots) name = "$label ${number++}"
            roots[name] = directory.path
        }
        clonedStorage()?.let { roots[CLONED] = it.path }
        return roots
    }

    /**
     * Where a cloned app, such as a second WhatsApp, keeps its files. The photo
     * index lists them, but they are outside the internal storage. Null when there
     * is none or Android does not let this app read it.
     */
    private fun clonedStorage(): File? {
        val users = context.getSystemService(UserManager::class.java).userProfiles
            .filter { it != Process.myUserHandle() }
            .map { it.hashCode() } // The number of the user, as in the path.
        val all = Environment.getExternalStorageDirectory().parentFile ?: return null
        return (users + USUAL_CLONE_USER).distinct()
            .map { File(all, "$it") }
            .firstOrNull { !it.list().isNullOrEmpty() }
    }

    /** Total and free bytes of each root. */
    private fun space(): Map<String, List<Long>> = buildMap {
        for ((name, path) in roots()) {
            if (name == CLONED) continue // Part of the internal storage.
            // A memory card can be pulled out at any moment.
            val stat = runCatching { StatFs(path) }.getOrNull() ?: continue
            put(name, listOf(stat.totalBytes, stat.availableBytes))
        }
    }

    private fun types(kind: String): String = when (kind) {
        "photos" -> "${FileColumns.MEDIA_TYPE_IMAGE}"
        "videos" -> "${FileColumns.MEDIA_TYPE_VIDEO}"
        else -> "${FileColumns.MEDIA_TYPE_IMAGE}, ${FileColumns.MEDIA_TYPE_VIDEO}"
    }

    /**
     * Photos, videos or both, of all volumes or one album. [from] starts the list
     * at a moment: before it for newest first, at or after it for oldest first.
     */
    private fun media(
        kind: String,
        album: String?,
        oldestFirst: Boolean,
        from: Long?,
        offset: Int,
        limit: Int,
    ): List<Map<String, Any?>> {
        val arguments = Bundle().apply {
            putInt(ContentResolver.QUERY_ARG_LIMIT, limit)
            putInt(ContentResolver.QUERY_ARG_OFFSET, offset)
            if (album != null) {
                putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(album))
            }
        }
        var extra = if (album == null) "" else " AND ${FileColumns.BUCKET_ID} = ?"
        if (from != null) extra += " AND $TAKEN ${if (oldestFirst) ">=" else "<"} $from"
        val found = mutableListOf<Map<String, Any?>>()
        queryMedia(kind, extra, arguments, oldestFirst) { cursor -> found += mediaRow(cursor) }
        return found
    }

    /** Every folder with photos or videos. The newest item is its cover. */
    @Synchronized // A second request waits for the first and uses its answer.
    private fun albums(kind: String): List<Map<String, Any?>> {
        // Changes whenever anything in the index does.
        val state = MediaStore.getExternalVolumeNames(context).associateWith {
            MediaStore.getVersion(context, it) to MediaStore.getGeneration(context, it)
        }
        knownAlbums[kind]?.let { (at, albums) -> if (at == state) return albums }
        return readAlbums(kind).also { knownAlbums[kind] = state to it }
    }

    private fun readAlbums(kind: String): List<Map<String, Any?>> {
        class Found(val name: String, val cover: Map<String, Any?>, var count: Int = 0)

        val albums = linkedMapOf<String, Found>()
        queryMedia(kind, "", Bundle()) { cursor ->
            val id = cursor.getString(4) ?: return@queryMedia
            val album = albums[id] ?: run {
                // The index can be behind: a deleted file must not be the cover.
                // Checking every file would take seconds on a full phone.
                if (!File(cursor.getString(0)).exists()) return@queryMedia
                Found(cursor.getString(5) ?: "Internal storage", mediaRow(cursor))
                    .also { albums[id] = it }
            }
            album.count++
        }
        return albums.map { (id, album) ->
            mapOf(
                "id" to id,
                "name" to album.name,
                "count" to album.count,
                "cover" to album.cover,
            )
        }
    }

    private fun mediaRow(cursor: Cursor): Map<String, Any?> = mapOf(
        "path" to cursor.getString(0),
        "video" to (cursor.getInt(1) == FileColumns.MEDIA_TYPE_VIDEO),
        "taken" to if (cursor.isNull(2)) cursor.getLong(3) * 1000 else cursor.getLong(2),
    )

    private fun queryMedia(
        kind: String,
        extraSelection: String,
        arguments: Bundle,
        oldestFirst: Boolean = false,
        onRow: (Cursor) -> Unit,
    ) {
        val columns = arrayOf(
            FileColumns.DATA,
            FileColumns.MEDIA_TYPE,
            FileColumns.DATE_TAKEN,
            FileColumns.DATE_MODIFIED,
            FileColumns.BUCKET_ID,
            FileColumns.BUCKET_DISPLAY_NAME,
        )
        arguments.putString(
            ContentResolver.QUERY_ARG_SQL_SELECTION,
            "${FileColumns.DATA} IS NOT NULL AND " +
                "${FileColumns.MEDIA_TYPE} IN (${types(kind)})$extraSelection",
        )
        arguments.putString(
            ContentResolver.QUERY_ARG_SQL_SORT_ORDER,
            if (oldestFirst) {
                "$TAKEN ASC, ${FileColumns._ID} ASC"
            } else {
                "$TAKEN DESC, ${FileColumns._ID} DESC"
            },
        )
        context.contentResolver.query(
            MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL),
            columns,
            arguments,
            null,
        )?.use { cursor ->
            while (cursor.moveToNext()) onRow(cursor)
        }
    }

    /** What a photo or video says about itself, as far as it can be read. */
    private fun details(file: File): Map<String, Any> {
        val type = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(file.extension.lowercase()) ?: return emptyMap()
        val found = mutableMapOf<String, Any?>()
        try {
            if (type.startsWith("image/")) imageDetails(file, found)
            if (type.startsWith("video/")) videoDetails(file, found)
        } catch (_: Exception) {
            // A damaged file still has what was read before the damage.
        }
        @Suppress("UNCHECKED_CAST")
        return found.filterValues { it != null } as Map<String, Any>
    }

    private fun imageDetails(file: File, found: MutableMap<String, Any?>) {
        val exif = ExifInterface(file.path)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, bounds)
        if (bounds.outWidth > 0 && bounds.outHeight > 0) {
            // Orientations 5 to 8 show the picture on its side.
            val turned = exif.getAttributeInt(ExifInterface.TAG_ORIENTATION, 1) in 5..8
            found["width"] = if (turned) bounds.outHeight else bounds.outWidth
            found["height"] = if (turned) bounds.outWidth else bounds.outHeight
        }
        // The camera's clock has no time zone, so it is passed on as text. UTC
        // on both sides only rewrites it, and strictness drops 0000:00:00.
        found["taken"] = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)?.let {
            fun format(pattern: String) = SimpleDateFormat(pattern, Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
                isLenient = false
            }
            format("yyyy:MM:dd HH:mm:ss").parse(it, ParsePosition(0))
                ?.let { time -> format("yyyy-MM-dd'T'HH:mm:ss").format(time) }
        }
        found["camera"] = camera(
            exif.getAttribute(ExifInterface.TAG_MAKE),
            exif.getAttribute(ExifInterface.TAG_MODEL),
        )
        fun number(tag: String) = exif.getAttributeDouble(tag, 0.0).takeIf { it > 0 }
        found["aperture"] = number(ExifInterface.TAG_F_NUMBER)
        found["exposure"] = number(ExifInterface.TAG_EXPOSURE_TIME)
        found["focalLength"] = number(ExifInterface.TAG_FOCAL_LENGTH)
        found["iso"] = exif.getAttributeInt(ExifInterface.TAG_ISO_SPEED_RATINGS, 0)
            .takeIf { it > 0 }
        val place = FloatArray(2)
        if (exif.getLatLong(place)) place(found, place[0].toDouble(), place[1].toDouble())
    }

    private fun videoDetails(file: File, found: MutableMap<String, Any?>) {
        val video = MediaMetadataRetriever()
        try {
            video.setDataSource(file.path)
            fun text(key: Int) = video.extractMetadata(key)
            val width = text(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull()
            val height = text(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()
            val rotation = text(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
            val turned = rotation == "90" || rotation == "270"
            found["width"] = if (turned) height else width
            found["height"] = if (turned) width else height
            found["duration"] =
                text(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            // Given in UTC, as 20261226T164700.000Z. Some cameras leave 1904.
            found["taken"] = text(MediaMetadataRetriever.METADATA_KEY_DATE)?.let {
                val format = SimpleDateFormat("yyyyMMdd'T'HHmmss", Locale.US)
                format.timeZone = TimeZone.getTimeZone("UTC")
                format.parse(it, ParsePosition(0))?.time?.takeIf { time -> time > 0 }
            }
            // Given as +37.4220-122.0840/
            text(MediaMetadataRetriever.METADATA_KEY_LOCATION)
                ?.let { Regex("([+-][0-9.]+)([+-][0-9.]+)").find(it) }
                ?.let {
                    val (latitude, longitude) = it.destructured
                    place(found, latitude.toDouble(), longitude.toDouble())
                }
        } finally {
            video.release()
        }
    }

    private fun camera(make: String?, model: String?): String? {
        val maker = make?.trim().orEmpty()
        val name = model?.trim().orEmpty()
        val full = if (name.startsWith(maker, ignoreCase = true)) name else "$maker $name"
        return full.trim().ifEmpty { null }
    }

    /** Both zero is what a file says when the place was taken out of it. */
    private fun place(found: MutableMap<String, Any?>, latitude: Double, longitude: Double) {
        if (latitude == 0.0 && longitude == 0.0) return
        found["latitude"] = latitude
        found["longitude"] = longitude
    }

    private fun thumbnail(file: File, size: Int): ByteArray? {
        val type = MimeTypeMap.getSingleton()
            .getMimeTypeFromExtension(file.extension.lowercase()) ?: return null
        val bitmap = when {
            type.startsWith("image/") -> ImageDecoder.decodeBitmap(
                ImageDecoder.createSource(file),
            ) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val longest = max(info.size.width, info.size.height)
                if (longest > size) {
                    val scale = size.toDouble() / longest
                    decoder.setTargetSize(
                        max(1, (info.size.width * scale).toInt()),
                        max(1, (info.size.height * scale).toInt()),
                    )
                }
            }
            type.startsWith("video/") ->
                ThumbnailUtils.createVideoThumbnail(file, Size(size, size), null)
            else -> return null
        }
        return ByteArrayOutputStream().use { out ->
            bitmap.compress(Bitmap.CompressFormat.JPEG, 85, out)
            bitmap.recycle()
            out.toByteArray()
        }
    }
}
