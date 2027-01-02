// Run with node LG/receiver.test.cjs. Exercise the real receiver with a controlled clock and no ALSA output.
const fs=require('fs'),vm=require('vm'),crypto=require('crypto'),events=require('events')
const src=fs.readFileSync(__dirname+'/receiver.js','utf8')
let stdin=new events.EventEmitter(),sock=new events.EventEmitter()
const master=crypto.randomBytes(32), who={address:'10.12.34.22',port:12345}
let reply,seen=0
sock.bind=()=>{}
sock.send=(b)=>{reply=b}
let clock=10000,heartbeat,closed
function fakeProc(){
 let p=new events.EventEmitter()
 p.stdin=new events.EventEmitter();p.stderr=new events.EventEmitter()
 p.stdin.write=()=>{seen++}
 p.kill=()=>{closed=true}
 return p
}
const sandbox={Buffer,process:{stdin,setgroups(){},setuid(){},setgid(){}},require:n=>n==='os'?{networkInterfaces:()=>({en0:[{family:'IPv4',address:'10.12.34.2',internal:false}]})}:n==='dgram'?{createSocket:()=>sock}:n==='child_process'?{spawn:fakeProc}:n==='./pair'?require('./pair'):require(n),setInterval:(fn,ms)=>{if(ms===250)heartbeat=fn},Date:{now:()=>clock}}
vm.runInNewContext(src,sandbox)
stdin.emit('data',master);stdin.emit('end')
for(let wait of [200,4500,30000,31000]){
 let id=crypto.randomBytes(16),hello=Buffer.concat([Buffer.from('GDH1'),id,crypto.randomBytes(16)])
 sock.emit('message',hello,who)
 const mac=(k,b)=>crypto.createHmac('sha256',k).update(b).digest()
 const key=mac(master,id).subarray(0,12),seed=mac(key,Buffer.concat([hello,reply.subarray(0,16)]))
 const iv=Buffer.alloc(12),e=crypto.createCipheriv('aes-128-gcm',seed.subarray(0,16),iv)
 const pcm=Buffer.concat([iv,e.update(Buffer.alloc(960)),e.final(),e.getAuthTag()])
 clock+=wait;seen=0;sock.emit('message',pcm,who)
 console.log('first packet after',wait,'ms: rendered',seen)
 if(seen!==(wait<=30000?1:0))throw Error("first packet timing")
 if(seen){
  closed=false;clock+=1000;heartbeat()
  if(closed)throw Error('early active timeout')
  clock+=250;heartbeat()
  if(!closed)throw Error('active session did not expire')
 }
}
