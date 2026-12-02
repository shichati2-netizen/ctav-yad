"""Offline GLM-OCR exp41 line recognition, JSON-lines protocol."""
import os
os.environ["HF_HUB_OFFLINE"]="1"
os.environ["TRANSFORMERS_OFFLINE"]="1"
os.environ["TOKENIZERS_PARALLELISM"]="false"
import sys,json,base64,io,traceback
from pathlib import Path
def send(value):
    print(json.dumps(value,ensure_ascii=True),flush=True)
def main():
    import torch
    from PIL import Image
    from transformers import AutoProcessor, AutoModelForImageTextToText
    root=Path(sys.argv[1]).resolve()
    torch.set_num_threads(min(4,os.cpu_count() or 1))
    torch.set_num_interop_threads(1)
    processor=AutoProcessor.from_pretrained(str(root),local_files_only=True,trust_remote_code=False)
    model=AutoModelForImageTextToText.from_pretrained(str(root),local_files_only=True,trust_remote_code=False,torch_dtype=torch.float32,attn_implementation="eager").eval()
    tokenizer=processor.tokenizer
    stop=tokenizer.convert_tokens_to_ids("<|user|>")
    if stop is None or stop==tokenizer.unk_token_id:
        raise RuntimeError("Expected GLM user terminator is absent")
    def recognize(raw):
        image=Image.open(io.BytesIO(raw)).convert("RGB")
        if image.width*image.height>30000000: raise ValueError("Image too large")
        image=image.resize((max(1,round(image.width*112/image.height)),112),Image.Resampling.LANCZOS)
        messages=[{"role":"user","content":[{"type":"image"},{"type":"text","text":"Text Recognition:"}]}]
        prompt=processor.apply_chat_template(messages,tokenize=False,add_generation_prompt=True)
        if not prompt.endswith("<think></think>\n"): prompt+="<think></think>\n"
        inputs=processor(text=[prompt],images=[image],return_tensors="pt")
        inputs.pop("token_type_ids",None)
        with torch.inference_mode():
            generated=model.generate(**inputs,do_sample=False,max_new_tokens=160,eos_token_id=stop,use_cache=True)
        ids=generated[0,inputs["input_ids"].shape[-1]:].tolist()
        if stop in ids: ids=ids[:ids.index(stop)]
        text=tokenizer.decode(ids,skip_special_tokens=True).strip()
        return text
    send({"ready":True,"engine":"glm-exp41-pytorch"})
    for line in sys.stdin:
        request={}
        try:
            request=json.loads(line)
            if request.get("op")=="close":break
            if request.get("op")!="recognize":raise ValueError("Unknown operation")
            raw=base64.b64decode(request["image"],validate=True)
            if len(raw)>20*1024*1024:raise ValueError("Image too large")
            text=recognize(raw)
            # The legacy UI expects a numeric confidence. Zero means unavailable, not a calibrated probability.
            send({"id":request["id"],"text":text,"confidence":0,"confidenceAvailable":False})
        except Exception as e:
            send({"id":request.get("id"),"error":str(e)})
if __name__=="__main__":
    try:main()
    except Exception as e:
        send({"ready":False,"error":str(e)})
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)
