"use strict";
const assert=require("node:assert/strict"),fs=require("node:fs"),os=require("node:os"),path=require("node:path"),http=require("node:http"),{EventEmitter}=require("node:events"),Module=require("node:module");
(async()=>{
 const appRoot=path.resolve(process.argv[2]), modelDir=path.resolve(process.argv[3]), helper=path.resolve(process.argv[4]);
 let chosen="", injected="", url="", upstreamHits=0;
 const original=Module._load;
 Module._load=function(name,...rest){if(name==="electron")return {dialog:{showOpenDialog:async()=>({canceled:false,filePaths:[chosen]}),showErrorBox:(title,msg)=>console.error(title,msg)}};return original.call(this,name,...rest);};
 const {attach}=require(helper);
 const upstream=http.createServer((req,res)=>{upstreamHits++;res.writeHead(200,{"Content-Type":"application/json"});res.end(JSON.stringify({results:[{text:"old",confidence:1}],engine:"mishkefet"}));});
 await new Promise(resolve=>upstream.listen(0,"127.0.0.1",resolve));
 const dataRoot=fs.mkdtempSync(path.join(os.tmpdir(),"ktav-model-test-"));
 const mainWindow=new EventEmitter();mainWindow.isDestroyed=()=>false;mainWindow.webContents=new EventEmitter();
 mainWindow.webContents.getURL=()=>url;mainWindow.webContents.executeJavaScript=async s=>{injected=s;};
 try {
   url=await attach({mainWindow,dataRoot,appRoot,baseUrl:"http://127.0.0.1:"+upstream.address().port});
   mainWindow.webContents.emit("did-finish-load");
   const token=injected.match(/\("([a-f0-9]{64})"\)$/)?.[1];assert.ok(token,"UI activation token not injected");
   async function api(action,method="GET"){const r=await fetch(url+"/__ktav_model/"+action,{method,headers:{"X-Ktav-Token":token}});const body=await r.json();assert.ok(r.ok,JSON.stringify(body));return body;}
   const jpeg=require(path.join(appRoot,"node_modules","jpeg-js"));
   const pixels=Buffer.alloc(240*64*4,255);for(let y=16;y<48;y++)for(let x=20;x<220;x++)if(x%19<3){const i=(y*240+x)*4;pixels[i]=pixels[i+1]=pixels[i+2]=20;}
   const img=jpeg.encode({data:pixels,width:240,height:64},90).data.toString("base64");
   for(const [mode,file] of [["base","line_int8.onnx"],["large","line_large_int8.onnx"]]){
      chosen=path.join(modelDir,file);
      const before=(await api("state")).mode;
      const picked=await api("pick/"+mode,"POST");assert.equal(picked.mode,before);assert.equal(picked.pending.mode,mode);
      const active=await api("activate","POST");assert.equal(active.mode,mode);assert.equal(active.ready,true);
      const r=await fetch(url+"/api/recognize",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({stream:true,lines:[{imageBase64:img},{imageBase64:img}]})});
      assert.equal(r.status,200);assert.match(r.headers.get("content-type"),/ndjson/);
      const events=(await r.text()).trim().split("\n").map(JSON.parse);assert.equal(events.length,3,JSON.stringify(events));assert.equal(events[2].done,true);
      for(const e of events){assert.equal(e.engine,mode);assert.ok(!e.error,JSON.stringify(e));}
      assert.equal(typeof events[0].text,"string");assert.ok(Number.isFinite(events[0].confidence));assert.equal(upstreamHits,0);
      assert.equal((await api("state")).lastEngine,mode);console.log("Real ONNX streaming inference passed",mode);
   }
   if(process.argv[5]){
     chosen=path.resolve(process.argv[5],"config.json");
     const picked=await api("pick/glm","POST");assert.equal(picked.pending.mode,"glm");
     assert.equal((await api("activate","POST")).mode,"glm");
     const r=await fetch(url+"/api/recognize",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({stream:true,lines:[{imageBase64:img}]})});
     assert.equal(r.status,200);const events=(await r.text()).trim().split("\n").map(JSON.parse);
     assert.equal(events.length,2,JSON.stringify(events));assert.equal(events[0].engine,"glm");assert.equal(typeof events[0].text,"string");assert.equal(events[1].done,true);assert.equal(upstreamHits,0);
     assert.equal((await api("state")).lastEngine,"glm");console.log("Real GLM exp41 offline OCR routing verified");
   }
   await api("pick/mishkefet","POST");await api("activate","POST");
   const res=await fetch(url+"/api/recognize",{method:"POST",body:"{}"});assert.equal((await res.json()).engine,"mishkefet");assert.equal(upstreamHits,1);
   console.log("Explicit model switching and routing verified");
 } finally {mainWindow.emit("closed");upstream.close();Module._load=original;}
})().catch(e=>{console.error(e);process.exitCode=1;});
