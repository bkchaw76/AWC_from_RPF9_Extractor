package com.awcradio.player
import android.app.PendingIntent
import android.content.Intent
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class RadioService : MediaSessionService() {
 private var session: MediaSession? = null
 override fun onCreate() {
  super.onCreate()
  val prefs = getSharedPreferences("radio", MODE_PRIVATE)
  val http = DefaultHttpDataSource.Factory().setConnectTimeoutMs(10000).setReadTimeoutMs(20000)
  val scoped = androidx.media3.datasource.ResolvingDataSource.Factory(http) { spec ->
   val remote = android.net.Uri.parse(prefs.getString("remote","https://radio.jdemak.com"))
   val user = prefs.getString("user","") ?: ""
   if(spec.uri.scheme=="https" && spec.uri.host==remote.host && spec.uri.port==remote.port && user.isNotEmpty()){
    val token=android.util.Base64.encodeToString((user+":"+(prefs.getString("pass","") ?: "")).toByteArray(),android.util.Base64.NO_WRAP)
    spec.withAdditionalHeaders(mapOf("Authorization" to "Basic "+token))
   } else spec
  }
  val player = ExoPlayer.Builder(this).setMediaSourceFactory(DefaultMediaSourceFactory(scoped)).build()
  player.setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MUSIC).build(),true)
  player.setHandleAudioBecomingNoisy(true)
  session = MediaSession.Builder(this,player).setSessionActivity(PendingIntent.getActivity(this,0,Intent(this,MainActivity::class.java),PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)).build()
 }
 override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session
 override fun onDestroy() { session?.let { it.player.release(); it.release() }; session=null; super.onDestroy() }
}
