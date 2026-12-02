"use strict";
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const { dialog } = require("electron");

const labels = { mishkefet:"Mishkefet-v1", base:"TrOCR Hebrew Base", large:"TrOCR Hebrew Large" };
function preprocess(jpeg, bytes) {
  const image = jpeg.decode(bytes, {useTArray:true});
  const w = Math.max(8, Math.min(2304, Math.round(image.width * 64 / image.height)));
  const plane = new Float32Array(384*384).fill(1);
  // Experimental folded 64px line, mirrored for Hebrew reading order.
  for(let y=0;y<64;y++) for(let x=0;x<w;x++){
    const sx=Math.min(image.width-1, Math.floor((w-1-x)*image.width/w));
    const sy=Math.min(image.height-1, Math.floor(y*image.height/64));
    const p=(sy*image.width+sx)*4;
    plane[(Math.floor(x/384)*64+y)*384+x%384]=((image.data[p]*.299+image.data[p+1]*.587+image.data[p+2]*.114)/127.5)-1;
  }
  const values=new Float32Array(plane.length*3);
  for(let c=0;c<3;c++)values.set(plane,c*plane.length);
  return {values, cols:Math.ceil(w/8)};
}
function decode(data, dims, chars, cols) {
  if(dims.length!==3||dims[0]!==1||dims[2]!==chars.length)throw Error("Unexpected CTC output shape: "+dims);
  let text="",prev=0,total=0,n=0;
  for(let t=0;t<Math.min(dims[1],cols);t++){
    let k=0;for(let i=1;i<chars.length;i++)if(data[t*chars.length+i]>data[t*chars.length+k])k=i;
    if(k&&k!==prev){text+=chars[k];total+=Math.min(1,Math.exp(data[t*chars.length+k]));n++;}
    prev=k;
  }
  return {text,confidence:n?total/n:0};
}
async function attach({mainWindow,dataRoot,appRoot,baseUrl}) {
  const settingsFile=path.join(dataRoot,"ocr-model-selection.json");
  let selected={mode:"mishkefet",file:""}, session=null, chars=null, selecting=false, busy=0;
  try{const s=JSON.parse(fs.readFileSync(settingsFile,"utf8"));if(s.mode==="base"||s.mode==="large")selected=s;}catch{}
  const ort=require(path.join(appRoot,"node_modules","onnxruntime-node"));
  const jpeg=require(path.join(appRoot,"node_modules","jpeg-js"));
  async function load(file){
    const c=JSON.parse(fs.readFileSync(path.join(path.dirname(file),"charset.json"),"utf8"));
    if(!Array.isArray(c.chars)||c.chars.length!==198||!c.chars.every(x=>typeof x==="string"))throw Error("charset.json must contain 198 classes");
    const s=await ort.InferenceSession.create(file,{executionProviders:["cpu"],intraOpNumThreads:2,interOpNumThreads:1});
    if(!s.inputNames.includes("pixel_values")||!s.inputNames.includes("cols")||!s.outputNames.includes("log_probs")){await s.release();throw Error("This ONNX graph is not a supported TrOCR CTC model");}
    try {
      const r=await s.run({pixel_values:new ort.Tensor("float32",new Float32Array(3*384*384).fill(1),[1,3,384,384]),cols:new ort.Tensor("int64",BigInt64Array.of(24n),[1])});
      if(r.log_probs.dims.join(",")!=="1,288,198")throw Error("Unsupported model output shape");
    }catch(e){await s.release();throw e;}
    return {s,chars:c.chars};
  }
  function save(next){fs.mkdirSync(dataRoot,{recursive:true});const tmp=settingsFile+".tmp";fs.writeFileSync(tmp,JSON.stringify(next));fs.renameSync(tmp,settingsFile);}
  async function showState(){
    if(mainWindow.isDestroyed())return;
    const label=labels[selected.mode]||labels.mishkefet;
    await mainWindow.webContents.executeJavaScript("(()=>{const e=document.getElementById('ktav-model-active');if(e)e.textContent="+JSON.stringify(label)+";})()").catch(()=>{});
  }
  async function choose(mode){
    if(selecting||busy){return dialog.showMessageBox(mainWindow,{type:"info",message:"יש לסיים את הזיהוי לפני החלפת המודל."});}
    selecting=true;
    try{
      if(mode==="mishkefet"){
        save({mode,file:""});selected={mode,file:""};if(session)await session.release();session=null;chars=null;
      }else{
        const result=await dialog.showOpenDialog(mainWindow,{title:"בחר קובץ "+labels[mode],properties:["openFile"],filters:[{name:"ONNX",extensions:["onnx"]}]});
        if(result.canceled)return;
        const file=result.filePaths[0],expected=mode==="base"?"line_int8.onnx":"line_large_int8.onnx";
        if(path.basename(file).toLowerCase()!==expected)throw Error("יש לבחור "+expected+" מתוך תיקיית המודל המחולצת, ליד charset.json");
        const candidate=await load(file);
        try{save({mode,file});}catch(e){await candidate.s.release();throw e;}
        const old=session;session=candidate.s;chars=candidate.chars;selected={mode,file};if(old)await old.release();
      }
      await showState();
      await dialog.showMessageBox(mainWindow,{type:"info",message:"מודל פעיל: "+labels[selected.mode],detail:selected.mode==="mishkefet"?"המודל המקורי":"גרסה ניסיונית: זיהוי CTC בסיסי, ללא מודל השפה וללא אימון עצמי."});
    }catch(e){dialog.showErrorBox("החלפת מודל נכשלה",String(e.message||e));}finally{selecting=false;}
  }
  if(selected.mode!=="mishkefet"){
    try{const c=await load(selected.file);session=c.s;chars=c.chars;}catch(e){dialog.showErrorBox("המודל שנשמר אינו זמין",String(e.message||e)+"\nחזרה למודל המקורי.");selected={mode:"mishkefet",file:""};}
  }
  const target=new URL(baseUrl);
  function json(res,status,value){res.writeHead(status,{"Content-Type":"application/json; charset=utf-8","Cache-Control":"no-store"});res.end(JSON.stringify(value));}
  const proxy=http.createServer(async(req,res)=>{
    const route=(req.url||"").split("?")[0];
    if(selected.mode!=="mishkefet"&&route==="/api/mishkefet/ready"){
      return json(res,200,{exists:!!session,ready:!!session,modelPath:selected.file});
    }
    if(selected.mode!=="mishkefet"&&route==="/api/adapt"&&req.method==="POST"){
      return json(res,409,{error:"אימון עצמי זמין רק במודל Mishkefet-v1"});
    }
    if(selected.mode!=="mishkefet"&&route==="/api/recognize"&&req.method==="POST"){
      if(selecting||!session)return json(res,409,{error:"המודל עדיין נטען"});
      busy++;
      try{
        let size=0;const chunks=[];
        for await(const chunk of req){size+=chunk.length;if(size>64*1024*1024)throw Error("קובץ גדול מדי");chunks.push(chunk);}
        const body=JSON.parse(Buffer.concat(chunks).toString("utf8"));
        const items=body.lines;if(!Array.isArray(items)||!items.length||items.length>400)throw Error("Invalid line batch");
        const results=[];
        for(const item of items){
          const input=preprocess(jpeg,Buffer.from(item.imageBase64,"base64"));
          const out=await session.run({pixel_values:new ort.Tensor("float32",input.values,[1,3,384,384]),cols:new ort.Tensor("int64",BigInt64Array.of(BigInt(input.cols)),[1])});
          results.push(decode(out.log_probs.data,out.log_probs.dims,chars,input.cols));
        }
        return json(res,200,{results,round:0,engine:selected.mode});
      }catch(e){return json(res,500,{error:String(e.message||e)});}finally{busy--;}
    }
    const upstream=http.request({hostname:target.hostname,port:target.port,path:req.url,method:req.method,headers:{...req.headers,host:target.host}},r=>{res.writeHead(r.statusCode||502,r.headers);r.pipe(res);});
    upstream.on("error",e=>{if(!res.headersSent)json(res,502,{error:e.message});else res.destroy(e);});req.pipe(upstream);
  });
  await new Promise((ok,fail)=>{proxy.once("error",fail);proxy.listen(0,"127.0.0.1",ok);});
  const url="http://127.0.0.1:"+proxy.address().port;
  mainWindow.webContents.on("will-navigate",(event,destination)=>{
    if(destination.startsWith("ktavyad-model://")){
      event.preventDefault();const mode=destination.slice("ktavyad-model://".length).replace(/\/$/,"");
      if(Object.hasOwn(labels,mode))void choose(mode);
    }
  });
  const inject=()=>{
    if(!mainWindow.webContents.getURL().startsWith(url))return;
    mainWindow.webContents.executeJavaScript("("+function(){
      if(document.getElementById("ktav-model-settings"))return;
      const root=document.createElement("div");root.id="ktav-model-settings";root.dir="rtl";
      root.style.cssText="position:fixed;left:0;top:25%;z-index:2147483647;font:14px Segoe UI,Arial;color:white";
      root.innerHTML='<button id="ktav-model-toggle" style="background:#334155;color:white;border:1px solid #64748b;padding:12px;border-radius:0 8px 8px 0;cursor:pointer">⚙ הגדרות</button><div id="ktav-model-panel" style="display:none;width:280px;padding:16px;background:#0f172a;border:1px solid #475569;border-radius:8px;box-shadow:0 8px 24px #0008"><b>הגדרות זיהוי כתב יד</b><p>מודל פעיל: <span id="ktav-model-active"></span></p><p>בחר מודל מתוך תיקייה מחולצת:</p></div>';
      const panel=root.querySelector("#ktav-model-panel");
      for(const [mode,label] of [["mishkefet","Mishkefet-v1 (מקורי)"],["base","TrOCR Hebrew Base"],["large","TrOCR Hebrew Large"]]){
        const b=document.createElement("button");b.textContent=label;b.style.cssText="display:block;width:100%;margin:8px 0;padding:9px;background:#334155;color:white;border:1px solid #64748b;border-radius:6px;cursor:pointer";b.onclick=()=>{window.location.href="ktavyad-model://"+mode;};panel.append(b);
      }
      const note=document.createElement("p");note.textContent="TrOCR: זיהוי ניסיוני ללא אימון עצמי ומודל שפה.";panel.append(note);
      root.querySelector("#ktav-model-toggle").onclick=()=>{panel.style.display=panel.style.display==="none"?"block":"none";};
      document.body.append(root);
    }.toString()+")()").then(showState).catch(()=>{});
  };
  mainWindow.webContents.on("did-finish-load",inject);
  mainWindow.once("closed",()=>{proxy.close();if(session)void session.release();});
  return url;
}
module.exports={attach,preprocess,decode};
