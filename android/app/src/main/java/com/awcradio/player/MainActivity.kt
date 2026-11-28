package com.awcradio.player
import android.app.Activity
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.content.ComponentName
import android.graphics.Color
import android.graphics.BitmapFactory
import android.widget.*
import android.view.ViewGroup
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.Executors

class MainActivity : Activity() {
 private val worker=Executors.newSingleThreadExecutor()
 private val handler=Handler(Looper.getMainLooper())
 private val prefs by lazy { getSharedPreferences("radio",MODE_PRIVATE) }
 private var controller:MediaController?=null
 private var future:com.google.common.util.concurrent.ListenableFuture<MediaController>?=null
 private lateinit var root:LinearLayout
 private lateinit var status:TextView
 private lateinit var title:TextView
 private lateinit var art:ImageView
 private lateinit var list:LinearLayout
 private var stations=emptyList<String>()
 private var current=""
 private var lastMeta=""
 private var busy=false
 private fun base()=(prefs.getString("url","http://192.168.8.8:8088") ?: "").trimEnd('/')
 private fun enc(s:String)=URLEncoder.encode(s,"UTF-8").replace("+","%20")
 private fun request(path:String):ByteArray {
  val b=base()
  val c=URL(b+path).openConnection() as HttpURLConnection
  c.connectTimeout=5000;c.readTimeout=5000;c.instanceFollowRedirects=false
  if(b.startsWith("https://")) {
   val u=prefs.getString("user","") ?: ""
   if(u.isNotEmpty()) c.setRequestProperty("Authorization","Basic "+android.util.Base64.encodeToString((u+":"+(prefs.getString("pass","") ?: "")).toByteArray(),android.util.Base64.NO_WRAP))
  }
  try { if(c.responseCode!=200) error("HTTP "+c.responseCode);return c.inputStream.use { it.readBytes() } } finally { c.disconnect() }
 }
 private fun label(s:String,size:Float):TextView=TextView(this).apply { text=s;textSize=size;setTextColor(Color.WHITE);setPadding(12,8,12,8) }
 private fun button(s:String, action:()->Unit)=Button(this).apply { text=s;setOnClickListener { action() } }
 override fun onCreate(savedInstanceState:Bundle?) {
  super.onCreate(savedInstanceState)
  root=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL;setPadding(20,48,20,20);setBackgroundColor(0xff15121d.toInt()) }
  val scroll=ScrollView(this);scroll.addView(root);setContentView(scroll)
  root.addView(label("AWC RADIO",26f))
  root.addView(button("Server settings"){ settings() })
  status=label("Connecting…",14f);root.addView(status)
  art=ImageView(this).apply { scaleType=ImageView.ScaleType.FIT_CENTER };root.addView(art,LinearLayout.LayoutParams(-1,500))
  title=label("Select a station",22f);root.addView(title)
  val controls=LinearLayout(this)
  controls.addView(button("Previous"){ step(-1) });controls.addView(button("Play / Pause"){controller?.let { if(it.isPlaying) it.pause() else it.play() }});controls.addView(button("Next"){step(1)})
  root.addView(controls)
  list=LinearLayout(this).apply {orientation=LinearLayout.VERTICAL};root.addView(list)
  val f=MediaController.Builder(this,SessionToken(this,ComponentName(this,RadioService::class.java))).buildAsync()
  future=f;f.addListener({try {controller=f.get();current=controller?.currentMediaItem?.mediaId ?: "";loadStations()}catch(e:Exception){status.text=e.message}},mainExecutor)
  handler.post(tick)
 }
 private fun loadStations(){
  worker.execute { try {
   val a=JSONArray(String(request("/api/stations")));val names=(0 until a.length()).map{a.getJSONObject(it).getString("name")}
   runOnUiThread { stations=names;list.removeAllViews();names.forEach { n->list.addView(button(n){play(n)}) };status.text="Connected • "+names.size+" stations" }
  }catch(e:Exception){runOnUiThread{status.text="Server unavailable: "+e.message}} }
 }
 private fun play(n:String){
  val p=controller ?: return
  current=n;lastMeta="";title.text=n;art.setImageDrawable(null)
  p.setMediaItem(MediaItem.Builder().setMediaId(n).setUri(base()+"/api/stations/"+enc(n)+"/stream").setMimeType("audio/mpeg").setMediaMetadata(MediaMetadata.Builder().setTitle(n).build()).build())
  p.prepare();p.play()
 }
 private fun step(d:Int){if(stations.isNotEmpty())play(stations[(stations.indexOf(current)+d+stations.size)%stations.size])}
 private val tick=object:Runnable{override fun run(){
  val n=current
  if(n.isNotEmpty()&&!busy){busy=true;worker.execute{
   try {
    val m=JSONObject(String(request("/api/stations/"+enc(n)+"/now")))
    val song=m.optString("title",n);val artist=m.optString("artist","")
    val raw=m.optString("artwork","");val path=if(raw.startsWith("/api/artwork/"))raw else "/api/logo/"+enc(n)
    val key=n+"|"+song+"|"+artist+"|"+path
    if(key!=lastMeta){
     val bytes=try{request(path)}catch(e:Exception){try{request("/api/logo/"+enc(n))}catch(e:Exception){null}}
     val bitmap=bytes?.let{BitmapFactory.decodeByteArray(it,0,it.size)}
     runOnUiThread {if(current==n){lastMeta=key;title.text=n+"\n"+song+"\n"+artist;art.setImageBitmap(bitmap);val p=controller;val item=p?.currentMediaItem;if(item!=null&&item.mediaId==n){p.replaceMediaItem(p.currentMediaItemIndex,item.buildUpon().setMediaMetadata(MediaMetadata.Builder().setTitle(song).setArtist(artist).setStation(n).setArtworkData(bytes,MediaMetadata.PICTURE_TYPE_FRONT_COVER).build()).build())}}}
    }
   }catch(e:Exception){}finally{handler.post{busy=false}}
  }}
  handler.postDelayed(this,5000)
 }}
 private fun settings(){
  val box=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL}
  fun field(h:String,v:String)=EditText(this).apply{hint=h;setText(v);box.addView(this)}
  val url=field("Server URL",base());val user=field("HTTPS username",prefs.getString("user","") ?: "");val pass=field("HTTPS password",prefs.getString("pass","") ?: "");pass.inputType=129
  android.app.AlertDialog.Builder(this).setTitle("Server settings").setView(box).setNegativeButton("Cancel",null).setPositiveButton("Save"){_,_->
   val b=url.text.toString().trim().trimEnd('/')
   val parsed=try{URL(b)}catch(e:Exception){null}
   if(parsed==null||parsed.protocol !in listOf("http","https")||parsed.userInfo!=null||parsed.host.isEmpty()||parsed.path.isNotEmpty()||parsed.query!=null||parsed.ref!=null){Toast.makeText(this,"Enter a valid server URL",Toast.LENGTH_LONG).show();return@setPositiveButton}
   controller?.stop();controller?.clearMediaItems();prefs.edit().putString("url",b).putString("user",user.text.toString()).putString("pass",pass.text.toString()).apply()
   // Recreate the service to refresh HTTP credentials.
   future?.let{MediaController.releaseFuture(it)};stopService(android.content.Intent(this,RadioService::class.java));recreate()
  }.show()
 }
 override fun onDestroy(){handler.removeCallbacksAndMessages(null);future?.let{MediaController.releaseFuture(it)};worker.shutdownNow();super.onDestroy()}
}
