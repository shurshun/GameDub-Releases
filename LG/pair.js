// webOS Node 0.12. Pairing is independent from audio sessions.
var crypto=require('crypto');
function pin(){
  var n;
  do { n=crypto.randomBytes(2).readUInt16BE(0); } while(n>=60000);
  return ('0000'+(n%10000)).slice(-4);
}
function hmac(key,data){return crypto.createHmac('sha256',key).update(data).digest();}
function seal(key,plain){
  var iv=crypto.randomBytes(12), e=crypto.createCipheriv('aes-128-gcm',key,iv);
  return Buffer.concat([iv,e.update(plain),e.final(),e.getAuthTag()]);
}
module.exports=function(master,notify,send){
  var pending=null,next=0;
  function forget(){
    if(pending && pending.code)notify('----');
    pending=null;
  }
  function expire(){
    if(pending && Date.now()>=pending.until)forget();
  }
  function packet(b,r){
    expire();
    var now=Date.now(), kind=b.toString('ascii',0,4), p=pending;
    if(kind==='GDP2' && b.length===85 && b[20]===4){
      if(p && p.host===r.address && p.hello.equals(b)){
        if(p.code)send(p.offer,r);
        return;
      }
      if(now<next || (p && p.code))return;
      var ec=crypto.createECDH('prime256v1'), pub=ec.generateKeys(), shared;
      try {shared=ec.computeSecret(b.slice(20));}catch(e){return;}
      if(!shared || shared.length!==32)return;
      var offer=Buffer.concat([new Buffer('GDO2'),b.slice(4,20),pub]);
      var key=hmac(shared,Buffer.concat([b,offer]));
      pending={hello:b,offer:offer,host:r.address,until:now+60000,
        rx:key.slice(0,16),tx:key.slice(16),code:pin(),left:3,cache:{}};
      next=now+30000;
      notify(pending.code);
      send(offer,r);
      return;
    }
    if(kind!=='GDV2'||b.length!==52||!p||p.host!==r.address||
       !b.slice(4,20).equals(p.hello.slice(4,20)))return;
    var tag=b.toString('hex',20);
    // Retries of a lost reply must not consume another attempt.
    if(p.cache[tag]){send(p.cache[tag],r);return;}
    if(!p.code)return;
    var entered;
    try{
      var d=crypto.createDecipheriv('aes-128-gcm',p.rx,b.slice(20,32));
      d.setAuthTag(b.slice(36));
      entered=Buffer.concat([d.update(b.slice(32,36)),d.final()]);
    }catch(e){return;}
    var diff=0;
    for(var i=0;i<4;i++)diff|=entered[i]^p.code.charCodeAt(i);
    var result;
    if(!diff){
      var id=crypto.randomBytes(16);
      result=Buffer.concat([new Buffer([0]),id,hmac(master,id).slice(0,12)]);
      p.left=0;
    }else{
      result=new Buffer([1,--p.left]);
    }
    if(!p.left){
      p.code=null;
      notify('----');
      if(!diff)next=now;
      else next=p.until;
    }
    var reply=Buffer.concat([b.slice(20,32),seal(p.tx,result)]);
    p.cache[tag]=reply;
    send(reply,r);
  }
  return {packet:packet,expire:expire};
};
