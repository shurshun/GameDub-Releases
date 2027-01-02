// LG webOS Node 0.12. Only authenticated PCM may acquire the speech device.
process.setgroups([]); process.setgid(29); process.setuid(99);
var c=require('crypto'), cp=require('child_process'), sock=require('dgram').createSocket('udp4');
// Keep the local /24 boundary without publishing an installation-specific address.
function localPeer(address){
  var interfaces=require('os').networkInterfaces();
  return Object.keys(interfaces).some(function(name){
    return interfaces[name].some(function(n){
      return n.internal===false && n.family==='IPv4' &&
        /^(10\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)/.test(n.address) &&
        n.address.split('.').slice(0,3).join('.')===address.split('.').slice(0,3).join('.');
    });
  });
}
var master,active,items=[],pair,lastOffer=0;
function mac(key,b){return c.createHmac('sha256',key).update(b).digest();}
function send(b,r){sock.send(b,0,b.length,r.port,r.address,function(){});}
function close(){
  var a=active; active=null;
  if(a && a.player) a.player.kill('SIGKILL');
}
function seal(a,text){
  var iv=c.randomBytes(12), e=c.createCipheriv('aes-128-gcm',a.back,iv);
  send(Buffer.concat([iv,e.update(new Buffer(text)),e.final(),e.getAuthTag()]),a.r);
}
function play(a,buf){
  if(!a.player){
    var p=a.player=cp.spawn('/usr/bin/aplay',['-D','hw:0,7','-t','raw','-f','S16_LE','-c','2','-r','48000','--period-size=512','--buffer-size=2048'],{stdio:['pipe','ignore','pipe']});
    function fail(){if(active===a){seal(a,'E');close();}}
    p.on('exit',fail);p.on('error',fail);p.stdin.on('error',fail);
    p.stderr.on('data',function(x){if(/underrun/i.test(x.toString()))a.under++;});
  }
  if(a.player.stdin.bufferSize>23040){close();return;}
  a.player.stdin.write(buf);
}
var silence=new Buffer(960);silence.fill(0);
sock.on('message',function(b,r){
  if(b.length<=85 && !localPeer(r.address))return;
  var now=Date.now(),type=b.toString('ascii',0,4);
  if(type==="GDP2"||type==="GDV2"){pair.packet(b,r);return;}
  if(b.length===36 && type==='GDH1'){
    if(now-lastOffer<50)return;lastOffer=now;
    var id=b.slice(4,20), key=mac(master,id).slice(0,12);
    var salt=c.randomBytes(16), seed=mac(key,Buffer.concat([b,salt]));
    var a={r:r,key:seed.slice(0,16),back:seed.slice(16),time:now,next:0,queue:{},high:-1,lost:0,under:0};
    items.unshift(a);items.length=Math.min(items.length,8);
    send(Buffer.concat([salt,mac(seed,new Buffer('GameDub LG 1'))]),r);
    return;
  }
  if(b.length!==988 && b.length!==29)return;
  var seq=b.readUInt32BE(8), pcm, a=null, list=active?[active].concat(items):items;
  for(var i=0;i<list.length;i++){
    var x=list[i];
    // Xbox negotiates WebRTC after the Mac opens the LG session.
    var timeout=x===active ? 1600 : 30000;
    if(x.r.address!==r.address||x.r.port!==r.port||seq<x.next||now-x.time>timeout)continue;
    try{
      var d=c.createDecipheriv('aes-128-gcm',x.key,b.slice(0,12));
      d.setAuthTag(b.slice(b.length-16));
      pcm=Buffer.concat([d.update(b.slice(12,b.length-16)),d.final()]);a=x;break;
    }catch(e){}
  }
  if(!a)return;
  if(pcm.length===1){if(a===active && pcm[0]===83)close();return;}
  if(a!==active){
    if(active){seal(a,'B');return;}
    active=a;items=[];
  }
  if(a.queue[seq])return;
  a.time=now;
  if(seq-a.next>24){a.lost+=seq-a.next;a.next=seq;a.queue={};}
  a.high=Math.max(a.high,seq);a.queue[seq]=pcm;
  while(active===a && (a.queue[a.next]||a.high-a.next>=3)){
    if(!a.queue[a.next])a.lost++;
    play(a,a.queue[a.next]||silence);delete a.queue[a.next++];
  }
});
setInterval(function(){
  var a=active;
  if(!a)return;
  if(Date.now()-a.time>1000){close();return;}
  seal(a,'P '+a.next+' '+a.lost+' '+a.under);
},250);
process.stdin.on('data',function(x){items.push(x);});
process.stdin.on('end',function(){
  master=Buffer.concat(items);items=[];
  if(master.length!==32)process.exit(1);
  pair=require("./pair")(master,function(msg){process.stdout.write(msg);},send);
  setInterval(pair.expire,500);
  sock.bind(47932,'0.0.0.0');
});
