// Isolated protocol checks for both webOS Node 0.12 and desktop Node.
var c=require('crypto'),assert=require('assert'),pair=require('./pair');
function check(mode){
  var master=c.randomBytes(32),code,offers=0,cleared=0,last;
  var handle=pair(master,function(s){
    if(s==='----')cleared++;else{code=s;offers++;}
  },function(b){last=b;});
  var who={address:'127.0.0.1'};
  function deliver(b){last=null;handle.packet(b,who);return last;}
  function mac(k,b){return c.createHmac('sha256',k).update(b).digest();}
  var ec=c.createECDH('prime256v1'),id=c.randomBytes(16);
  var hello=Buffer.concat([new Buffer('GDP2'),id,ec.generateKeys()]);
  var offer=deliver(hello);
  assert(offer && offer.length===85 && /^[0-9]{4}$/.test(code));
  assert(deliver(hello).equals(offer) && offers===1);
  var key=mac(ec.computeSecret(offer.slice(20)),Buffer.concat([hello,offer]));
  function request(s){
    var iv=c.randomBytes(12),e=c.createCipheriv('aes-128-gcm',key.slice(0,16),iv);
    return Buffer.concat([new Buffer('GDV2'),id,iv,e.update(new Buffer(s)),e.final(),e.getAuthTag()]);
  }
  function verify(s){
    var msg=request(s),resp=deliver(msg);
    assert(resp && resp.equals(deliver(msg)));
    assert(resp.slice(0,12).equals(msg.slice(20,32)));
    var d=c.createDecipheriv('aes-128-gcm',key.slice(16),resp.slice(12,24));
    d.setAuthTag(resp.slice(-16));
    return Buffer.concat([d.update(resp.slice(24,-16)),d.final()]);
  }
  var wrong=code==='0000'?'0001':'0000';
  if(mode==='expiry'){
    setTimeout(function(){
      handle.expire();assert(!deliver(request(code)) && cleared===1);
      console.log('60s expiration OK');
    },60100);
    return;
  }
  for(var left=2;left>=0;left--){
    if(left===0 && mode==='valid')break;
    var status=verify(wrong);
    assert(status[0]===1 && status[1]===left);
  }
  if(mode==='valid'){
    var result=verify(code);
    assert(result.length===29 && result[0]===0);
    assert(mac(master,result.slice(1,17)).slice(0,12).equals(result.slice(17)));
  }
  assert(!deliver(request(code)) && cleared===1);
  console.log(mode+' and retry OK');
}
check('valid');check('locked');check('expiry');
