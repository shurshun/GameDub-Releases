// No network in this process. Only the system notification tool needs root.
var cp=require('child_process'), input=[];
process.stdin.on('data',function(b){input.push(b);});
process.stdin.on('end',function(){
  var secret=Buffer.concat(input);
  if(secret.length!==32) process.exit(1);
  var rx=cp.spawn('/usr/bin/node',['/var/lib/webosbrew/gamedub/receiver.js'],
    {stdio:['pipe','pipe','ignore'],cwd:'/',env:{PATH:'/bin:/usr/bin',LC_ALL:'C'}});
  rx.stdin.end(secret);
  rx.on('exit',function(){process.exit(1);});
  var inputText='',timers=[];
  rx.stdout.on('data',function(data){
    inputText+=data.toString('utf8');
    while(inputText.length>=4){
      var msg=inputText.slice(0,4);
      inputText=inputText.slice(4);
      if(msg==='----') {
        timers.forEach(clearTimeout);timers=[];
      }else if(/^[0-9]{4}$/.test(msg)) display(msg);
    }
  });
  function display(code){
    function toast(){
      cp.execFile('/usr/bin/luna-send',['-n','1','luna://com.webos.notification/createToast',
        JSON.stringify({message:'GameDub · '+code})],{timeout:2000},function(){});
    }
    toast();
    timers=[setTimeout(toast,7000),setTimeout(toast,18000),setTimeout(toast,35000)];
  }
});
