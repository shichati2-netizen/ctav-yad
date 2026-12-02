"use strict";
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const crypto = require("node:crypto");
const { dialog, shell, app } = require("electron");
const {spawn}=require("node:child_process");
const os=require("node:os");
const readline=require("node:readline");

const labels = { mishkefet:"Mishkefet-v1", base:"TrOCR Hebrew Base", large:"TrOCR Hebrew Large",glm:"GLM-OCR Hebrew exp41 (local)" };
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
  let selected={mode:"mishkefet",file:""}, session=null, chars=null, selecting=false, busy=0, failure="", lastEngine="", runningEngine="", pending=null; const token=crypto.randomBytes(32).toString("hex");
  try{const s=JSON.parse(fs.readFileSync(settingsFile,"utf8"));if(["base","large","glm"].includes(s.mode))selected=s;}catch{}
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
  async function loadGlm(next){
    const root=path.dirname(next.file);
    if(!fs.existsSync(next.file)||!fs.existsSync(next.python))throw Error("GLM model config or offline Python runtime missing");
    const metadata=JSON.parse(fs.readFileSync(path.join(root,"SOURCE.json"),"utf8"));
    if(metadata.source!=="cyttic/exp41-glmocr-line-allreal-synpunct"||metadata.format!=="safetensors")throw Error("Choose the exact Hebrew exp41 model package (Safetensors).");
    const proc=spawn(next.python,["-u",path.join(__dirname,"glm-exp41-worker.py"),root],{windowsHide:true,stdio:["pipe","pipe","pipe"],env:{...process.env,HF_HUB_OFFLINE:"1",TRANSFORMERS_OFFLINE:"1",PYTHONUTF8:"1"}});
    let seq=0,dead=false,err="",waiting=new Map(),resolveReady,rejectReady;
    const ready=new Promise((resolve,reject)=>{resolveReady=resolve;rejectReady=reject;});
    const timer=setTimeout(()=>{rejectReady(Error("GLM model loading timed out: "+err));proc.kill();},360000);
    const fail=e=>{dead=true;clearTimeout(timer);rejectReady(e);for(const x of waiting.values()){clearTimeout(x.timer);x.reject(e);}waiting.clear();};
    proc.on("error",fail);proc.on("exit",(c)=>fail(Error("GLM worker exited ("+c+"): "+err)));
    proc.stderr.on("data",c=>{err=(err+c.toString()).slice(-3000);});
    proc.stdin.on("error",fail);
    readline.createInterface({input:proc.stdout}).on("line",line=>{
      let m;try{m=JSON.parse(line);}catch{return;}
      if(Object.hasOwn(m,"ready")){clearTimeout(timer);if(m.ready&&m.engine==="glm-exp41-pytorch")resolveReady();else rejectReady(Error(m.error||"Unexpected GLM engine"));return;}
      const p=waiting.get(m.id);if(!p)return;waiting.delete(m.id);clearTimeout(p.timer);
      if(m.error)p.reject(Error(m.error));else p.resolve({text:String(m.text),confidence:0});
    });
    try{await ready;}catch(e){proc.kill();throw e;}
    return {s:{get alive(){return !dead;},recognize(image){return new Promise((resolve,reject)=>{
      if(dead)return reject(Error("GLM worker is not running"));
      const id=++seq;const timer=setTimeout(()=>{waiting.delete(id);reject(Error("GLM recognition timed out"));proc.kill();},300000);
      waiting.set(id,{resolve,reject,timer});proc.stdin.write(JSON.stringify({id,op:"recognize",image})+"\n");
    });},async release(){if(!dead)proc.kill();}},chars:null};
  }
  async function loadSelection(next){return next.mode==="glm"?loadGlm(next):load(next.file);}
  function save(next){fs.mkdirSync(dataRoot,{recursive:true});const tmp=settingsFile+".tmp";fs.writeFileSync(tmp,JSON.stringify(next));fs.renameSync(tmp,settingsFile);}
  function state(){return {mode:selected.mode,file:selected.file,ready:selected.mode==="mishkefet"||!!session&&session.alive!==false,loading:selecting,error:failure,lastEngine,runningEngine,pending,busy:busy>0};}
  async function pick(mode){
    if(selecting||busy)throw Error("יש לסיים את הזיהוי לפני החלפת המודל.");
    if(!Object.hasOwn(labels,mode))throw Error("מודל לא מוכר");
    if(mode==="mishkefet"){pending={mode,file:""};return state();}
    selecting=true;
    try {
      if(mode==="glm"){
        const result=await dialog.showOpenDialog(mainWindow,{title:"בחר config.json בתיקיית GLM-OCR-Hebrew-exp41",properties:["openFile"],filters:[{name:"Model config",extensions:["json"]}]});
        if(result.canceled)return state();
        const file=result.filePaths[0];if(path.basename(file)!=="config.json")throw Error("בחר config.json");
        let python=path.join(path.dirname(path.dirname(file)),"GLM-OCR-Runtime","python.exe");
        if(!fs.existsSync(python)){
          const runtime=await dialog.showOpenDialog(mainWindow,{title:"בחר python.exe מתוך GLM-OCR-Runtime",properties:["openFile"],filters:[{name:"Python executable",extensions:["exe"]}]});
          if(runtime.canceled)return state();python=runtime.filePaths[0];
        }
        pending={mode,file,python};return state();
      }
      const result=await dialog.showOpenDialog(mainWindow,{title:"בחר קובץ "+labels[mode],properties:["openFile"],filters:[{name:"ONNX",extensions:["onnx"]}]});
      if(!result.canceled){
        const file=result.filePaths[0], expected=mode==="base"?"line_int8.onnx":"line_large_int8.onnx";
        if(path.basename(file).toLowerCase()!==expected)throw Error("יש לבחור "+expected+" מתוך תיקיית המודל המחולצת");
        if(!fs.existsSync(path.join(path.dirname(file),"charset.json")))throw Error("charset.json חסר בתיקיית המודל");
        pending={mode,file};
      }
    }finally{selecting=false;}
    return state();
  }
  async function activate(){
    if(selecting||busy||!pending)throw Error("בחר מודל וסיים זיהוי פעיל לפני החלפה.");
    selecting=true;
    try{
      const next=pending;
      const candidate=next.mode==="mishkefet"?null:await loadSelection(next);
      try{save(next);}catch(e){if(candidate)await candidate.s.release();throw e;}
      const old=session;session=candidate?.s||null;chars=candidate?.chars||null;selected=next;pending=null;failure="";lastEngine="";
      if(old)await old.release();
    }finally{selecting=false;}
    return state();
  }
  if(selected.mode!=="mishkefet"){
    try{const c=await loadSelection(selected);session=c.s;chars=c.chars;}catch(e){failure=String(e.message||e);dialog.showErrorBox("המודל שנשמר אינו זמין",failure+"\nיש לבחור מודל תקין בהגדרות. לא מבוצעת חזרה אוטומטית.");}
  }
  const target=new URL(baseUrl);
  function json(res,status,value){res.writeHead(status,{"Content-Type":"application/json; charset=utf-8","Cache-Control":"no-store"});res.end(JSON.stringify(value));}
  const proxy=http.createServer(async(req,res)=>{
    const route=(req.url||"").split("?")[0];
    if(route.startsWith("/__ktav_model/")){
      if(req.headers["x-ktav-token"]!==token)return json(res,403,{error:"Unauthorized"});
      try{
        if(route==="/__ktav_model/state"&&req.method==="GET")return json(res,200,state());
        if(req.method!=="POST")return json(res,405,{error:"Method not allowed"});
        if(route==="/__ktav_model/activate")return json(res,200,await activate());
        if(route==="/__ktav_model/updates"){
          if(busy||selecting)throw Error("יש לסיים את הזיהוי לפני עדכון.");
          const answer=await dialog.showMessageBox(mainWindow,{type:"question",title:"עדכון תוכנה",message:"עדכון KtavYad",detail:"בדוק והורד עדכון מדף הפרסומים, או התקן חבילת עדכון מלאה/דיפרנציאלית מקומית עם manifest. עדכוני החלפת מודל הקטנים מותקנים באמצעות Install-Update.cmd שבחבילה.",buttons:["פתח דף פרסומים","עדכון מקובץ ZIP עם manifest","ביטול"],defaultId:0,cancelId:2,noLink:true});
          if(answer.response===0)await shell.openExternal("https://github.com/shichati2-netizen/ctav-yad/releases");
          if(answer.response===1){
            const source=path.join(__dirname,"Update-KtavYad.ps1");
            if(!fs.existsSync(source))throw Error("קובץ מנגנון העדכון חסר");
            const root=path.dirname(path.dirname(process.execPath));
            if(!fs.existsSync(path.join(root,"Application","KtavYad.exe")))throw Error("תיקיית התקנה לא מזוהה");
            const temp=fs.mkdtempSync(path.join(os.tmpdir(),"ktav-updater-"));
            const script=path.join(temp,"Update-KtavYad.ps1");fs.copyFileSync(source,script);
            const quote=v=>"'"+String(v).replace(/'/g,"''")+"'";
            const command="& "+quote(script)+" -Root "+quote(root)+" -Mode local -AppPid "+process.pid;
            const child=spawn("powershell.exe",["-NoProfile","-STA","-ExecutionPolicy","Bypass","-EncodedCommand",Buffer.from(command,"utf16le").toString("base64")],{detached:true,windowsHide:true,stdio:"ignore"});
            child.once("error",e=>dialog.showErrorBox("עדכון נכשל",e.message));
            child.once("spawn",()=>{child.unref();app.quit();});
          }
          return json(res,200,state());
        }
        if(route.startsWith("/__ktav_model/pick/"))return json(res,200,await pick(route.split("/").pop()));
        return json(res,404,{error:"Not found"});
      }catch(e){return json(res,400,{error:String(e.message||e),state:state()});}
    }
    if(selected.mode!=="mishkefet"&&route==="/api/mishkefet/ready"){
      return json(res,200,{exists:!!session,ready:!!session,modelPath:selected.file});
    }
    if(selected.mode!=="mishkefet"&&route==="/api/adapt"&&req.method==="POST"){
      return json(res,409,{error:"אימון עצמי זמין רק במודל Mishkefet-v1"});
    }
    if(selected.mode!=="mishkefet"&&route==="/api/recognize"&&req.method==="POST"){
      if(selecting||!session||session.alive===false)return json(res,409,{error:failure||"המודל עדיין נטען",engine:selected.mode});
      busy++;
      try{
        let size=0;const chunks=[];
        for await(const chunk of req){size+=chunk.length;if(size>64*1024*1024)throw Error("קובץ גדול מדי");chunks.push(chunk);}
        const body=JSON.parse(Buffer.concat(chunks).toString("utf8"));
        const items=body.lines;if(!Array.isArray(items)||!items.length||items.length>400)throw Error("Invalid line batch");
        const results=[]; const streaming=body.stream===true; const active=selected.mode; runningEngine=active;
        if(streaming)res.writeHead(200,{"Content-Type":"application/x-ndjson; charset=utf-8","Cache-Control":"no-cache, no-transform","X-Ktav-Engine":active});
        for(const item of items){
          if(res.destroyed)break;
          let result;
          if(active==="glm")result=await session.recognize(item.imageBase64);
          else {
            const input=preprocess(jpeg,Buffer.from(item.imageBase64,"base64"));
            const out=await session.run({pixel_values:new ort.Tensor("float32",input.values,[1,3,384,384]),cols:new ort.Tensor("int64",BigInt64Array.of(BigInt(input.cols)),[1])});
            result=decode(out.log_probs.data,out.log_probs.dims,chars,input.cols);
          }
          results.push(result);
          if(streaming&&!res.destroyed)res.write(JSON.stringify({...result,round:0,engine:active})+"\n");
        }
        if(results.length===items.length)lastEngine=active;
        if(streaming){if(!res.destroyed)res.end(JSON.stringify({done:true,engine:active})+"\n");return;}
        return json(res,200,{results,round:0,engine:active});
      }catch(e){if(res.headersSent){if(!res.destroyed)res.end(JSON.stringify({error:String(e.message||e),engine:selected.mode})+"\n");return;}return json(res,500,{error:String(e.message||e),engine:selected.mode});}finally{busy--;runningEngine="";}
    }
    const isOriginalOcr=route==="/api/recognize"&&req.method==="POST";
    if(isOriginalOcr){if(selecting)return json(res,409,{error:"המודל עדיין נטען"});busy++;runningEngine="mishkefet";}
    const upstream=http.request({hostname:target.hostname,port:target.port,path:req.url,method:req.method,headers:{...req.headers,host:target.host}},r=>{res.writeHead(r.statusCode||502,r.headers);if(isOriginalOcr&&r.statusCode===200){let tail="";r.on("data",c=>{tail=(tail+c.toString()).slice(-4096);});r.on("end",()=>{if(!tail.includes('"error"'))lastEngine="mishkefet";});}r.pipe(res);});
    if(isOriginalOcr){let finished=false;const end=()=>{if(!finished){finished=true;busy--;runningEngine="";}};res.once("finish",end);res.once("close",end);}
    upstream.on("error",e=>{if(!res.headersSent)json(res,502,{error:e.message});else res.destroy(e);});req.pipe(upstream);
  });
  await new Promise((ok,fail)=>{proxy.once("error",fail);proxy.listen(0,"127.0.0.1",ok);});
  const url="http://127.0.0.1:"+proxy.address().port;
  const inject=()=>{
    if(new URL(mainWindow.webContents.getURL()).origin!==url)return;
    mainWindow.webContents.executeJavaScript("("+function(token){
      if(document.getElementById("ktav-model-settings"))return;
      const labels={mishkefet:"Mishkefet-v1",base:"TrOCR Hebrew Base",large:"TrOCR Hebrew Large",glm:"GLM-OCR Hebrew exp41"};
      const root=document.createElement("div");root.id="ktav-model-settings";root.dir="rtl";
      root.style.cssText="position:fixed;left:12px;top:12px;z-index:2147483647;font:14px Segoe UI,Arial;color:white;max-width:calc(100vw - 24px)";
      root.innerHTML='<button id="ktav-model-toggle" style="background:#334155;color:white;border:1px solid #64748b;padding:10px;border-radius:8px;cursor:pointer">⚙ הגדרות זיהוי</button><button id="ktav-update" style="background:#1d4ed8;color:white;border:1px solid #64748b;padding:10px;border-radius:8px;cursor:pointer;margin:0 6px">⬇ עדכון תוכנה</button><span id="ktav-model-active" style="padding:8px;background:#0f172a;border-radius:8px;margin-right:6px"></span><div id="ktav-model-panel" style="display:none;width:340px;max-width:90vw;max-height:78vh;overflow:auto;padding:18px;background:#0f172a;border:1px solid #475569;border-radius:10px;box-shadow:0 8px 24px #0008"><b>בחירת מנוע זיהוי פעיל</b><p id="ktav-current"></p><label>מודל לבחירה <select id="ktav-choice" style="display:block;width:100%;padding:8px;background:#334155;color:white"><option value="mishkefet">Mishkefet-v1</option><option value="base">TrOCR Hebrew Base</option><option value="large">TrOCR Hebrew Large</option><option value="glm">GLM-OCR Hebrew exp41 (Safetensors)</option></select></label><button id="ktav-pick">1. בחר קובץ מודל</button><p id="ktav-pending" style="overflow-wrap:anywhere"></p><button id="ktav-apply">2. הפעל את המודל הנבחר</button><p id="ktav-error" style="color:#fca5a5;overflow-wrap:anywhere"></p><p id="ktav-last"></p><p style="font-size:12px;color:#cbd5e1">GLM: בחר config.json מהמודל ואת מנוע Python המקומי; ציון ביטחון אינו זמין. בחירת קובץ בלבד אינה מפעילה אותו.</p><button id="ktav-close">סגור הגדרות</button></div>';
      const el=id=>root.querySelector("#"+id);
      for(const id of ["ktav-pick","ktav-apply","ktav-close"])el(id).style.cssText="display:block;width:100%;margin:10px 0;padding:10px;background:"+(id==="ktav-apply"?"#166534":"#334155")+";color:white;border:1px solid #64748b;border-radius:6px;cursor:pointer";
      document.body.append(root);
      let st=null,working=false;
      async function api(action,method="GET"){
        const r=await fetch("/__ktav_model/"+action,{method,headers:{"X-Ktav-Token":token},cache:"no-store"});
        const v=await r.json();if(!r.ok)throw Error(v.error||"HTTP "+r.status);return v;
      }
      function render(){
        if(!st)return;const name=labels[st.mode];
        el("ktav-model-active").textContent="פעיל: "+name+(st.ready?"":" (לא זמין)");
        el("ktav-current").textContent="מודל פעיל: "+name+" | "+(st.ready?"מוכן":"לא זמין");
        el("ktav-pending").textContent=st.pending?"נבחר: "+labels[st.pending.mode]+" "+st.pending.file:"לא נבחר קובץ חדש";
        el("ktav-last").textContent="מנוע שסיים זיהוי: "+(labels[st.lastEngine]||"טרם בוצע");
        if(st.runningEngine)el("ktav-model-active").textContent="מזהה בפועל: "+labels[st.runningEngine];
        el("ktav-update").disabled=working||st.busy;
        el("ktav-apply").textContent=working?"טוען / בודק…":"2. הפעל את המודל הנבחר";
        el("ktav-apply").disabled=working||st.busy||!st.pending||st.pending.mode!==el("ktav-choice").value;
        el("ktav-pick").disabled=working||st.busy;
        if(st.error)el("ktav-error").textContent=st.error;
      }
      async function action(name){if(working)return;working=true;render();el("ktav-error").textContent="";try{st=await api(name,"POST");}catch(e){el("ktav-error").textContent=e.message;}finally{working=false;render();}}
      el("ktav-choice").onchange=render;
      el("ktav-pick").onclick=()=>action("pick/"+el("ktav-choice").value);
      el("ktav-apply").onclick=()=>action("activate");
      el("ktav-update").onclick=()=>action("updates");
      el("ktav-model-toggle").onclick=()=>{el("ktav-model-panel").style.display=el("ktav-model-panel").style.display==="none"?"block":"none";};
      el("ktav-close").onclick=()=>{el("ktav-model-panel").style.display="none";};
      async function refresh(){if(working)return;try{const next=await api("state");if(!st)el("ktav-choice").value=next.mode;st=next;render();}catch(e){el("ktav-error").textContent=e.message;}}
      void refresh();setInterval(refresh,1000);
      const originalLabels=new WeakMap();
      const updateLabels=()=>{if(!st)return;const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);let n;while(n=walker.nextNode()){
        if(root.contains(n))continue;const t=n.nodeValue;if(!t)continue;
        // Old static UI strings are descriptions, not the source of truth for OCR execution.
        let old=originalLabels.get(n);
        if(!old && (t.includes("מזהה כתב יד עם ")||t.includes("מתמלל כתב יד עברי ·")||t.includes("זיהוי אוטומטי עם Mishkefet-v1"))){old=t;originalLabels.set(n,old);}
        if(old){let v=old.replace(/מזהה כתב יד עם (Mishkefet-v1|TrOCR Hebrew Base|TrOCR Hebrew Large)/g,"מזהה כתב יד (המנוע מופיע בסרגל ההגדרות)").replace(/מתמלל כתב יד עברי · Mishkefet-v1/g,"מתמלל כתב יד עברי").replace(/זיהוי אוטומטי עם Mishkefet-v1/g,"זיהוי אוטומטי עם המודל הפעיל");if(v!==t)n.nodeValue=v;}
      }};
      setInterval(updateLabels,600);
    }.toString()+")("+JSON.stringify(token)+")").catch(console.error);
  };
  mainWindow.webContents.on("did-finish-load",inject);
  mainWindow.once("closed",()=>{proxy.close();if(session)void session.release();});
  return url;
}
module.exports={attach,preprocess,decode};
