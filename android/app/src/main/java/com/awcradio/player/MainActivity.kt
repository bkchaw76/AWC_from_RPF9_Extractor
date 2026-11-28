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
import android.view.View
import android.view.Gravity
import android.graphics.drawable.GradientDrawable
import android.text.TextWatcher
import android.text.Editable
import androidx.media3.common.Player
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
 private lateinit var songLabel:TextView
 private lateinit var artistLabel:TextView
 private var health=0
 private var healthySince=0L
 private var lastAdvance=0L
 private var lastPosition=-1L
 private var healthDetail="Offline"
 private lateinit var art:ImageView
 private lateinit var list:LinearLayout
 private lateinit var home:LinearLayout
 private lateinit var expanded:LinearLayout
 private lateinit var miniTitle:TextView
 private lateinit var miniArt:ImageView
 private lateinit var live:TextView
 private lateinit var next:TextView
 private lateinit var progress:ProgressBar
 private lateinit var times:TextView
 private lateinit var totalTime:TextView
 private lateinit var playButton:IconButton
 private lateinit var miniPlay:IconButton
 private lateinit var star:IconButton
 private lateinit var search:EditText
 private var favoritesOnly=false
 private lateinit var radioTab:Button
 private lateinit var favTab:Button
 private var startTime=0.0
 private var endTime=0.0
 private var sleepUntil=0L
 private var activeBase=""
 private val logos=android.util.LruCache<String,android.graphics.Bitmap>(48)
 private val images=Executors.newFixedThreadPool(3)
 private fun local()=prefs.getString("local","http://192.168.8.8:8088")!!.trimEnd('/')
 private fun remote()=prefs.getString("remote","https://radio.jdemak.com")!!.trimEnd('/')
 private fun codec()=prefs.getString("codec","mp3")!!
 private fun rate()=prefs.getInt("rate",128)
 private fun dp(n:Int)=(n*resources.displayMetrics.density).toInt()
 private fun rounded(c:Int,r:Int)=GradientDrawable().apply{setColor(c);cornerRadius=dp(r).toFloat()}
 private fun favs()=prefs.getStringSet("favorites",emptySet())!!.toSet()
 private var stations=emptyList<String>()
 private var current=""
 private var lastMeta=""
 private var busy=false
 private fun base()=activeBase.ifEmpty{local()}
 private fun enc(s:String)=URLEncoder.encode(s,"UTF-8").replace("+","%20")
 private fun request(path:String,b:String=base(),post:Boolean=false):ByteArray {
  val c=URL(b+path).openConnection() as HttpURLConnection
  c.connectTimeout=5000;c.readTimeout=5000;c.instanceFollowRedirects=false
  if(post){c.requestMethod="POST";c.setRequestProperty("Origin",b)}
  if(b.startsWith("https://") && b==remote()) {
   val u=prefs.getString("user","awcradio") ?: ""
   if(u.isNotEmpty()) c.setRequestProperty("Authorization","Basic "+android.util.Base64.encodeToString((u+":"+(prefs.getString("pass","") ?: "")).toByteArray(),android.util.Base64.NO_WRAP))
  }
  try { if(c.responseCode!=200) error("HTTP "+c.responseCode);return c.inputStream.use { it.readBytes() } } finally { c.disconnect() }
 }
 private fun label(s:String,size:Float):TextView=TextView(this).apply { text=s;textSize=size;setTextColor(Color.WHITE);setPadding(12,8,12,8) }
 private inner class IconButton(val symbol:String,val diameter:Int,val circle:Int?,action:()->Unit):Button(this@MainActivity){
  private val pen=android.graphics.Paint(3)
  init { text="";contentDescription=symbol;minWidth=0;minHeight=0;minimumWidth=0;minimumHeight=0;setPadding(0,0,0,0);background=android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x33ffffff),rounded(circle ?: Color.TRANSPARENT,diameter/2),rounded(Color.WHITE,diameter/2));layoutParams=LinearLayout.LayoutParams(dp(diameter),dp(diameter));setOnClickListener{action()} }
  var paused=true
  var filled=false
  override fun onDraw(c:android.graphics.Canvas){
   super.onDraw(c);c.save();c.translate(width/2f,height/2f);val scale=dp(if(diameter>=70)32 else 24)/24f;c.scale(scale,scale);pen.color=if(circle!=null)0xff171321.toInt() else if(symbol=="Favourite")0xffffcf69.toInt() else Color.WHITE;pen.style=android.graphics.Paint.Style.FILL;pen.strokeWidth=2f;pen.strokeCap=android.graphics.Paint.Cap.ROUND;pen.strokeJoin=android.graphics.Paint.Join.ROUND
   fun triangle(a:Float,b:Float,d:Float){val p=android.graphics.Path();p.moveTo(a,-9f);p.lineTo(b,0f);p.lineTo(a,9f);p.close();c.drawPath(p,pen)}
   when(symbol){
    "Play" -> if(paused)triangle(-7f,9f,0f) else {c.drawRoundRect(-7f,-9f,-2f,9f,1f,1f,pen);c.drawRoundRect(2f,-9f,7f,9f,1f,1f,pen)}
    "Previous" -> {triangle(8f,-7f,0f);c.drawRoundRect(-10f,-9f,-8f,9f,1f,1f,pen)}
    "Next" -> {triangle(-8f,7f,0f);c.drawRoundRect(8f,-9f,10f,9f,1f,1f,pen)}
    "Collapse" -> {pen.style=android.graphics.Paint.Style.STROKE;val p=android.graphics.Path();p.moveTo(-8f,-3f);p.lineTo(0f,5f);p.lineTo(8f,-3f);c.drawPath(p,pen)}
    "Favourite" -> {val p=android.graphics.Path();for(i in 0..9){val a=Math.PI*i/5-Math.PI/2;val r=if(i%2==0)11 else 5;val x=(kotlin.math.cos(a)*r).toFloat();val y=(kotlin.math.sin(a)*r).toFloat();if(i==0)p.moveTo(x,y) else p.lineTo(x,y)};p.close();pen.style=if(filled)android.graphics.Paint.Style.FILL else android.graphics.Paint.Style.STROKE;c.drawPath(p,pen)}
   };c.restore()
  }
 }
 private fun button(s:String, action:()->Unit)=Button(this).apply { text=s;isAllCaps=false;setTextColor(Color.WHITE);textSize=14f;minHeight=0;minimumHeight=0;setPadding(dp(12),dp(12),dp(12),dp(12));background=android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x33ffffff),rounded(0xff30374a.toInt(),10),null);setOnClickListener { action() } }
 override fun onCreate(savedInstanceState:Bundle?) {
  super.onCreate(savedInstanceState)
  window.statusBarColor=0xff11131b.toInt();window.navigationBarColor=0xff11131b.toInt()
  root=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL;setBackgroundColor(0xff11131b.toInt());fitsSystemWindows=true}
  setContentView(root)
  home=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL;setPadding(dp(16),dp(12),dp(16),dp(8))}
  root.addView(home,LinearLayout.LayoutParams(-1,-1))
  home.addView(label("📻 AWC Radio",26f).apply{setTextColor(0xffff7458.toInt())})
  status=label("Connecting…",14f);home.addView(status)
  val nav=LinearLayout(this)
  radioTab=button("Radio"){favoritesOnly=false;renderStations()};nav.addView(radioTab,LinearLayout.LayoutParams(0,-2,1f).apply{setMargins(0,0,dp(4),0)})
  favTab=button("★ Favourites"){favoritesOnly=true;renderStations()};nav.addView(favTab,LinearLayout.LayoutParams(0,-2,1f).apply{setMargins(0,0,dp(4),0)});styleTabs()
  nav.addView(button("Settings"){settings()},LinearLayout.LayoutParams(0,-2,1f));home.addView(nav)
  search=EditText(this).apply{hint="Find a station";setTextColor(Color.WHITE);setHintTextColor(0xffaab2c1.toInt());setSingleLine(true)};home.addView(search)
  search.addTextChangedListener(object:TextWatcher{override fun beforeTextChanged(s:CharSequence?,start:Int,count:Int,after:Int){};override fun onTextChanged(s:CharSequence?,start:Int,before:Int,count:Int){renderStations()};override fun afterTextChanged(s:Editable?){} })
  val scroll=ScrollView(this);list=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL};scroll.addView(list);home.addView(scroll,LinearLayout.LayoutParams(-1,0,1f))
  val mini=LinearLayout(this).apply{gravity=Gravity.CENTER_VERTICAL;setPadding(dp(8),dp(8),dp(8),dp(8));background=rounded(0xff1c2230.toInt(),12)}
  miniArt=ImageView(this).apply{scaleType=ImageView.ScaleType.FIT_CENTER};mini.addView(miniArt,LinearLayout.LayoutParams(dp(58),dp(58)))
  miniTitle=label("Choose a station",15f);mini.addView(miniTitle,LinearLayout.LayoutParams(0,-2,1f))
  miniArt.setOnClickListener{expand(true)};miniTitle.setOnClickListener{expand(true)}
  miniPlay=IconButton("Play",54,0xffff7458.toInt()){toggle()};mini.addView(miniPlay);home.addView(mini)
  val panel=ScrollView(this).apply{visibility=View.GONE; background=GradientDrawable(GradientDrawable.Orientation.TL_BR,intArrayOf(0xff663047.toInt(),0xff181321.toInt()))}
  expanded=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL;gravity=Gravity.CENTER_HORIZONTAL;setPadding(dp(24),dp(16),dp(24),dp(24))};panel.addView(expanded);root.addView(panel,LinearLayout.LayoutParams(-1,-1))
  val top=LinearLayout(this).apply{gravity=Gravity.CENTER_VERTICAL}
  top.addView(IconButton("Collapse",48,null){expand(false)})
  live=label("OFFLINE",13f).apply{gravity=Gravity.CENTER;setOnClickListener{android.app.AlertDialog.Builder(this@MainActivity).setTitle("Stream health").setMessage(healthDetail).setPositiveButton("OK",null).show()}};top.addView(live,LinearLayout.LayoutParams(0,-2,1f))
  star=IconButton("Favourite",48,null){if(current.isNotEmpty()){val f=favs().toMutableSet();if(!f.add(current))f.remove(current);prefs.edit().putStringSet("favorites",f).apply();updatePlayer();renderStations()}};top.addView(star);expanded.addView(top,LinearLayout.LayoutParams(-1,-2))
  art=ImageView(this).apply{scaleType=ImageView.ScaleType.FIT_CENTER;contentDescription="Switch artwork";setOnClickListener{prefs.edit().putBoolean("album",!prefs.getBoolean("album",true)).apply();lastMeta=""}}
  val size=minOf(resources.displayMetrics.widthPixels-dp(96),(resources.displayMetrics.heightPixels*0.36).toInt());art.background=rounded(0xff211925.toInt(),24);art.clipToOutline=true;expanded.addView(art,LinearLayout.LayoutParams(size,size).apply{topMargin=dp(28);bottomMargin=dp(20)})
  title=label("Select a station",28f).apply{gravity=Gravity.CENTER};expanded.addView(title)
  songLabel=label("",21f).apply{gravity=Gravity.CENTER;typeface=android.graphics.Typeface.create("sans-serif",android.graphics.Typeface.BOLD)};expanded.addView(songLabel)
  artistLabel=label("",16f).apply{gravity=Gravity.CENTER;setTextColor(0xffb9b5bf.toInt())};expanded.addView(artistLabel)
  progress=ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal).apply{max=1000;progressTintList=android.content.res.ColorStateList.valueOf(Color.WHITE);progressBackgroundTintList=android.content.res.ColorStateList.valueOf(0xff605866.toInt())};expanded.addView(progress,LinearLayout.LayoutParams(-1,dp(6)).apply{topMargin=dp(20)})
  val timeRow=LinearLayout(this).apply{orientation=LinearLayout.HORIZONTAL}
  times=label("0:00",13f).apply{gravity=Gravity.START;setPadding(0,dp(4),0,0);setTextColor(0xffb9b5bf.toInt())};totalTime=label("0:00",13f).apply{gravity=Gravity.END;setPadding(0,dp(4),0,0);setTextColor(0xffb9b5bf.toInt())};timeRow.addView(times,LinearLayout.LayoutParams(0,-2,1f));timeRow.addView(totalTime,LinearLayout.LayoutParams(0,-2,1f));expanded.addView(timeRow,LinearLayout.LayoutParams(-1,-2))
  val controls=LinearLayout(this).apply{gravity=Gravity.CENTER}
  controls.addView(IconButton("Previous",60,null){step(-1)});playButton=IconButton("Play",76,Color.WHITE){toggle()};controls.addView(playButton);controls.addView(IconButton("Next",60,null){step(1)});expanded.addView(controls,LinearLayout.LayoutParams(-1,-2).apply{topMargin=dp(8);bottomMargin=dp(24)})
  expanded.addView(button("◷ Sleep timer"){val options=arrayOf("Off","15 minutes","30 minutes","60 minutes","90 minutes");android.app.AlertDialog.Builder(this).setItems(options){_,i->sleepUntil=if(i==0)0 else System.currentTimeMillis()+listOf(0,15,30,60,90)[i]*60000L}.show()})
  next=label("Next up: Not available",15f).apply{gravity=Gravity.CENTER;setTextColor(0xffaaa8b5.toInt())};expanded.addView(next,LinearLayout.LayoutParams(-1,-2).apply{topMargin=dp(12)})
  val f=MediaController.Builder(this,SessionToken(this,ComponentName(this,RadioService::class.java))).buildAsync()
  future=f;f.addListener({try {controller=f.get();current=controller?.currentMediaItem?.mediaId ?: "";loadStations()}catch(e:Exception){status.text=e.message}},mainExecutor)
  handler.post(tick)
 }
 private fun loadStations(){
  worker.execute { try {
   var found="";var payload:ByteArray?=null;for(b in listOf(local(),remote()).distinct()){try{payload=request("/api/stations",b);found=b;break}catch(e:Exception){}};val a=JSONArray(String(payload ?: error("Both servers unavailable")));val names=(0 until a.length()).map{a.getJSONObject(it).getString("name")}
   runOnUiThread { activeBase=found;stations=names;renderStations();status.text=(if(found==local())"Local" else "Remote")+" • "+names.size+" stations" }
  }catch(e:Exception){runOnUiThread{status.text="Server unavailable: "+e.message}} }
 }
 private fun play(n:String){
  val p=controller ?: return
  current=n;lastMeta="";title.text=n;songLabel.text="";artistLabel.text="";health=0;healthySince=0;lastPosition=-1;lastAdvance=android.os.SystemClock.elapsedRealtime();miniTitle.text=n;art.setImageDrawable(null);miniArt.setImageBitmap(logos.get(n));renderStations()
  p.setMediaItem(MediaItem.Builder().setMediaId(n).setUri(base()+"/api/stations/"+enc(n)+"/stream?codec="+codec()+"&bitrate="+rate()).setMimeType(if(codec()=="aac")"audio/aac" else "audio/mpeg").setMediaMetadata(MediaMetadata.Builder().setTitle(n).build()).build())
  p.prepare();p.play()
 }
 private fun step(d:Int){if(stations.isNotEmpty())play(stations[(stations.indexOf(current)+d+stations.size)%stations.size])}
 private val tick=object:Runnable{override fun run(){
  updatePlayer()
  val n=current
  if(n.isNotEmpty()&&!busy){busy=true;worker.execute{
   try {
    val m=JSONObject(String(request("/api/stations/"+enc(n)+"/now")))
    val kind=m.optString("kind","song").lowercase();val music=kind in listOf("song","music","track");val song=if(music)m.optString("title",n) else when(kind){"talk"->"Talk";"ad","ads","advertisement"->"Advertisement";"jingle","jingles"->"Station jingle";"dj","voice","voiceover"->"DJ voice-over";"news"->"News";else->kind.replace("_"," ").replaceFirstChar{it.uppercase()}};val artist=if(music)m.optString("artist","") else ""
    val raw=m.optString("artwork","");val path=if(music&&prefs.getBoolean("album",true)&&raw.startsWith("/api/artwork/"))raw else "/api/logo/"+enc(n)
    val key=n+"|"+song+"|"+artist+"|"+path
    if(key!=lastMeta){
     val bytes=try{request(path)}catch(e:Exception){try{request("/api/logo/"+enc(n))}catch(e:Exception){null}}
     val bitmap=bytes?.let{BitmapFactory.decodeByteArray(it,0,it.size)}
     runOnUiThread {if(current==n){lastMeta=key;title.text=n;songLabel.text=song;artistLabel.text=artist;miniTitle.text=android.text.SpannableString(n+"\n"+song+(if(artist.isNotBlank())" — "+artist else "")).apply{setSpan(android.text.style.StyleSpan(android.graphics.Typeface.BOLD),0,n.length,33);setSpan(android.text.style.ForegroundColorSpan(0xffa6adbd.toInt()),n.length+1,length,33);setSpan(android.text.style.RelativeSizeSpan(0.85f),n.length+1,length,33)};art.setImageBitmap(bitmap);miniArt.setImageBitmap(bitmap ?: logos.get(n));startTime=m.optDouble("start",0.0);endTime=m.optDouble("end",0.0);next.text="Next up: "+(m.optJSONObject("next_song")?.let{listOf(it.optString("title"),it.optString("artist")).filter{v->v.isNotBlank()}.joinToString(" — ")} ?: "Not available");val p=controller;val item=p?.currentMediaItem;if(item!=null&&item.mediaId==n){p.replaceMediaItem(p.currentMediaItemIndex,item.buildUpon().setMediaMetadata(MediaMetadata.Builder().setTitle(song).setArtist(artist).setStation(n).setArtworkData(bytes,MediaMetadata.PICTURE_TYPE_FRONT_COVER).build()).build())}}}
    }
   }catch(e:Exception){}finally{handler.post{busy=false}}
  }}
  handler.postDelayed(this,1000)
 }}
 private fun settings(){
  val box=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL}
  fun field(h:String,v:String)=EditText(this).apply{hint=h;setText(v);box.addView(this)}
  val url=field("Local server URL",local());val remoteField=field("Remote server URL",remote());val user=field("HTTPS username",prefs.getString("user","") ?: "");val pass=field("HTTPS password",prefs.getString("pass","") ?: "");pass.inputType=129
  val format=Spinner(this);format.adapter=ArrayAdapter(this,android.R.layout.simple_spinner_dropdown_item,listOf("mp3","aac"));format.setSelection(if(codec()=="aac")1 else 0);box.addView(format)
  val quality=Spinner(this);box.addView(quality)
  fun updateRates(preferred:Int){val rates=if(format.selectedItem.toString()=="aac")listOf(128,192,256,384) else listOf(128,192,256,320);quality.adapter=ArrayAdapter(this,android.R.layout.simple_spinner_dropdown_item,rates);quality.setSelection(rates.indexOf(preferred).let{if(it>=0)it else 0})}
  updateRates(rate())
  format.onItemSelectedListener=object:android.widget.AdapterView.OnItemSelectedListener{
   override fun onItemSelected(parent:android.widget.AdapterView<*>?,view:View?,position:Int,id:Long){updateRates(quality.selectedItem as? Int ?: rate())}
   override fun onNothingSelected(parent:android.widget.AdapterView<*>?){}
  }
  val boost=Switch(this).apply{text="DJ voice-over boost (+4 dB)";isEnabled=false};box.addView(boost)
  val boostStatus=TextView(this).apply{text="Reading server setting…";setPadding(dp(8),dp(4),dp(8),dp(8))};box.addView(boostStatus)
  val boostServer=base()
  worker.execute {
   try {
    val gain=JSONObject(String(request("/api/settings",boostServer))).getInt("dj_gain_db")
    runOnUiThread {
     boost.isChecked=gain==4
     boost.isEnabled=true
     boostStatus.text="Shared server setting • applies to all listeners"
     boost.setOnCheckedChangeListener { _,checked ->
      boost.isEnabled=false
      worker.execute {
       try {
        val actual=JSONObject(String(request("/api/settings/dj-gain?gain_db="+(if(checked)4 else 0),boostServer,true))).getInt("dj_gain_db")
        runOnUiThread { boost.isEnabled=true;boostStatus.text=if(actual==4)"DJ boost enabled (+4 dB)" else "DJ boost off" }
       } catch(e:Exception) {
        runOnUiThread { boostStatus.text="Update failed; reopen settings to retry" }
       }
      }
     }
    }
   } catch(e:Exception) {
    runOnUiThread { boostStatus.text="DJ boost unavailable on server" }
   }
  }
  android.app.AlertDialog.Builder(this).setTitle("Server settings").setView(box).setNegativeButton("Cancel",null).setPositiveButton("Save"){_,_->
   val b=url.text.toString().trim().trimEnd('/')
   val parsed=try{URL(b)}catch(e:Exception){null}
   if(parsed==null||parsed.protocol !in listOf("http","https")||parsed.userInfo!=null||parsed.host.isEmpty()||parsed.path.isNotEmpty()||parsed.query!=null||parsed.ref!=null){Toast.makeText(this,"Enter a valid server URL",Toast.LENGTH_LONG).show();return@setPositiveButton}
   val rb=remoteField.text.toString().trim().trimEnd('/');val ru=try{URL(rb)}catch(e:Exception){null};if(ru==null||ru.protocol!="https"||ru.userInfo!=null||ru.host.isEmpty()||ru.path.isNotEmpty()||ru.query!=null||ru.ref!=null){Toast.makeText(this,"Remote URL must use HTTPS",Toast.LENGTH_LONG).show();return@setPositiveButton};val c=format.selectedItem.toString();val q=quality.selectedItem as Int;controller?.stop();controller?.clearMediaItems();prefs.edit().putString("local",b).putString("remote",rb).putString("codec",c).putInt("rate",if(c=="mp3"&&q==384)320 else if(c=="aac"&&q==320)256 else q).putString("user",user.text.toString()).putString("pass",pass.text.toString()).apply()
   // Recreate the service to refresh HTTP credentials.
   future?.let{MediaController.releaseFuture(it)};stopService(android.content.Intent(this,RadioService::class.java));recreate()
  }.show()
 }
 private fun expand(open:Boolean){if(current.isEmpty()&&open)return;home.visibility=if(open)View.GONE else View.VISIBLE;(expanded.parent as View).visibility=if(open)View.VISIBLE else View.GONE}
 override fun onBackPressed(){if(home.visibility==View.GONE)expand(false) else super.onBackPressed()}
 private fun toggle(){val p=controller ?: return;if(p.playWhenReady)p.pause() else if(current.isNotEmpty())play(current)}
 private fun updatePlayer(){val p=controller;val playing=p?.playWhenReady==true;miniPlay.paused=!playing;playButton.paused=!playing;miniPlay.contentDescription=if(playing)"Pause" else "Play";playButton.contentDescription=miniPlay.contentDescription;star.filled=favs().contains(current);miniPlay.invalidate();playButton.invalidate();star.invalidate();val clock=android.os.SystemClock.elapsedRealtime();val position=p?.currentPosition ?: 0L;val buffer=p?.totalBufferedDuration ?: 0L
  if(position!=lastPosition){lastPosition=position;lastAdvance=clock}
  val raw=if(!playing||p==null||p.playbackState==Player.STATE_IDLE||p.playbackState==Player.STATE_ENDED)0 else if(p.playbackState==Player.STATE_BUFFERING||clock-lastAdvance>2500)1 else if(!p.isPlaying||buffer<500)2 else 3
  if(raw==3){if(healthySince==0L)healthySince=clock;health=if(clock-healthySince>=5000)3 else if(health==0)2 else health}else{healthySince=0;health=raw}
  val color=when(health){3->0xff22c55e.toInt();2->0xffeab308.toInt();1->0xffef4444.toInt();else->0xff888888.toInt()}
  val statusText=when(health){3->"▂ ▄ ▆  LIVE";2->"▂ ▄  LIVE";1->"▂  LIVE";else->"OFFLINE"}
  val format=codec().uppercase()+" · "+rate()+" kbps";val styled=android.text.SpannableString(statusText+"\n"+format);styled.setSpan(android.text.style.ForegroundColorSpan(color),0,statusText.length,33);styled.setSpan(android.text.style.ForegroundColorSpan(0xffe9ad60.toInt()),statusText.length+1,styled.length,33);live.setLineSpacing(dp(6).toFloat(),1f);live.text=styled
  healthDetail="Status: "+when(health){3->"Healthy";2->"Low buffer or recovering";1->"Buffering or stalled";else->"Offline"}+"\nBuffered: "+buffer+" ms\nFormat: "+format;
  val dur=(endTime-startTime).coerceAtLeast(0.0);val pos=(System.currentTimeMillis()/1000.0-startTime).coerceIn(0.0,dur);progress.progress=if(dur>0)(pos/dur*1000).toInt() else 0;val left=String.format("%d:%02d",pos.toInt()/60,pos.toInt()%60);val right=String.format("%d:%02d",dur.toInt()/60,dur.toInt()%60);times.text=left;totalTime.text=right;if(sleepUntil>0&&System.currentTimeMillis()>=sleepUntil){p?.pause();sleepUntil=0}}
 private fun styleTabs(){for((b,active) in listOf(radioTab to !favoritesOnly,favTab to favoritesOnly)){b.background=rounded(if(active)0xffff7458.toInt() else 0xff30374a.toInt(),10);b.setTextColor(if(active)0xff11131b.toInt() else Color.WHITE)}}
 private fun renderStations(){styleTabs();list.removeAllViews();val names=stations.filter{(!favoritesOnly||favs().contains(it))&&it.contains(search.text.toString(),true)};for(group in names.chunked(2)){val row=LinearLayout(this);for(n in group){val tile=LinearLayout(this).apply{orientation=LinearLayout.VERTICAL;gravity=Gravity.CENTER;setPadding(dp(8),dp(12),dp(8),dp(12));background=rounded(if(n==current)0xff373043.toInt() else 0xff212633.toInt(),13);setOnClickListener{play(n)}};val img=ImageView(this).apply{scaleType=ImageView.ScaleType.FIT_CENTER};tile.addView(img,LinearLayout.LayoutParams(dp(90),dp(90)));tile.addView(label(n,14f).apply{gravity=Gravity.CENTER});row.addView(tile,LinearLayout.LayoutParams(0,dp(150),1f).apply{setMargins(dp(5),dp(5),dp(5),dp(5))});val cached=logos.get(n);if(cached!=null)img.setImageBitmap(cached) else images.execute{try{val bytes=request("/api/logo/"+enc(n));val bm=BitmapFactory.decodeByteArray(bytes,0,bytes.size);if(bm!=null){logos.put(n,bm);runOnUiThread{img.setImageBitmap(bm)}}}catch(e:Exception){}}};if(group.size==1)row.addView(View(this),LinearLayout.LayoutParams(0,1,1f));list.addView(row)}}
 override fun onDestroy(){handler.removeCallbacksAndMessages(null);future?.let{MediaController.releaseFuture(it)};worker.shutdownNow();images.shutdownNow();super.onDestroy()}
}
