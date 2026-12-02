param([Parameter(Mandatory=$true)][string]$Source)
$ErrorActionPreference='Stop'
function Replace-Required([string]$text,[string]$old,[string]$new){
  $old=$old.Replace([string][char]13,'')
  $new=$new.Replace([string][char]13,'')
  if(-not $text.Contains($old)){throw "Streaming patch anchor missing: $old"}
  return $text.Replace($old,$new)
}
$route=Join-Path $Source 'src/app/api/recognize/route.ts'
@'
import { recognizeJpeg } from "@/lib/mishkefet/engine";
export const dynamic = "force-dynamic";
export const maxDuration = 300;
export async function POST(request: Request) {
  const body = (await request.json().catch(() => null)) as { lines?: { imageBase64?: string }[]; stream?: boolean } | null;
  const items = (body?.lines ?? []).filter(l => typeof l?.imageBase64 === "string" && l.imageBase64.length > 0);
  if (!items.length) return Response.json({ error: "אין שורות לזיהוי" }, { status: 400 });
  if (body?.stream) {
    const encoder = new TextEncoder();
    let cancelled = false;
    const stream = new ReadableStream<Uint8Array>({
      async start(controller) {
        const send = (data: object) => { if (!cancelled) controller.enqueue(encoder.encode(JSON.stringify(data) + "\n")); };
        try {
          for (const item of items) {
            if (cancelled || request.signal.aborted) break;
            const r = await recognizeJpeg(Buffer.from(item.imageBase64!, "base64"));
            send({ text: r.text, confidence: r.confidence, round: r.round });
          }
          send({ done: true });
        } catch (err) {
          send({ error: err instanceof Error ? err.message : String(err) });
        } finally {
          if (!cancelled) controller.close();
        }
      },
      cancel() { cancelled = true; }
    });
    return new Response(stream, { headers: { "Content-Type": "application/x-ndjson; charset=utf-8", "Cache-Control": "no-cache, no-transform", "X-Accel-Buffering": "no" } });
  }
  try {
    const results: { text: string; confidence: number }[] = [];
    let round = 0;
    for (const item of items) {
      const r = await recognizeJpeg(Buffer.from(item.imageBase64!, "base64"));
      round = r.round;
      results.push({ text: r.text, confidence: r.confidence });
    }
    return Response.json({ results, round, engine: "mishkefet-v1" });
  } catch (err) {
    return Response.json({ error: err instanceof Error ? err.message : String(err) }, { status: 500 });
  }
}
'@ | Set-Content -LiteralPath $route -Encoding utf8
@'
import type { RecognizeResult } from "./apiTypes";
export async function recognizeOnServer(
  crops: string[],
  onProgress?: (done: number, total: number) => void,
  onLine?: (result: RecognizeResult, index: number) => void,
): Promise<RecognizeResult[]> {
  const out: RecognizeResult[] = [];
  // Bounded requests preserve compatibility with the existing local server.
  for (let offset = 0; offset < crops.length; offset += 6) {
    const chunk = crops.slice(offset, offset + 6);
    const response = await fetch("/api/recognize", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ stream: true, lines: chunk.map(imageBase64 => ({ imageBase64 })) }),
    });
    if (!response.ok || !response.body) throw new Error("Mishkefet: HTTP " + response.status);
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let pending = "", finished = false;
    const consume = (line: string) => {
      if (!line.trim()) return;
      const event = JSON.parse(line) as RecognizeResult & { done?: boolean; error?: string };
      if (event.error) throw new Error(event.error);
      if (event.done) { finished = true; return; }
      if (typeof event.text !== "string" || typeof event.confidence !== "number") throw new Error("Invalid OCR result");
      const result = { text: event.text, confidence: event.confidence };
      out.push(result);
      onLine?.(result, out.length - 1);
      onProgress?.(out.length, crops.length);
    };
    try {
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        pending += decoder.decode(value, { stream: true });
        const parts = pending.split("\n");
        pending = parts.pop() || "";
        parts.forEach(consume);
      }
      pending += decoder.decode();
      consume(pending);
      if (!finished || out.length !== offset + chunk.length) throw new Error("זרם הזיהוי נקטע");
    } finally { await reader.cancel().catch(() => {}); reader.releaseLock(); }
  }
  return out;
}
'@ | Set-Content -LiteralPath (Join-Path $Source 'src/lib/recognize.ts') -Encoding utf8
$pipeline=Join-Path $Source 'src/lib/pipeline.ts'
$p=(Get-Content -LiteralPath $pipeline -Raw).Replace([string][char]13,'')
$p=Replace-Required $p '  maxLines?: number;' @'
  maxLines?: number;
  onLine?: (line: PipelineLine) => void;
  onReset?: () => void;
'@
$p=Replace-Required $p 'onStatus("מזהה כתב יד עם Mishkefet-v1…", 25);' 'onStatus("מזהה כתב יד עם Mishkefet-v1…", 25);'
$p=Replace-Required $p '25 + Math.round((done / total) * 65)),' @'
25 + Math.round((done / total) * 65)),
        (r, i) => opts.onLine?.({ idx: i, box: boxes[i], imageBase64: crops[i], raw: r.text, confidence: r.confidence }),
'@
$p=Replace-Required $p '  if (opts.useOcr && !texts && boxes.length) {' @'
  if (opts.useOcr && !texts && boxes.length) {
    opts.onReset?.();
'@
Set-Content -LiteralPath $pipeline -Value $p -Encoding utf8
@'
export async function* openPages(file: File, onCount: (count: number) => void): AsyncGenerator<File> {
  if (file.type !== "application/pdf" && !/\.pdf$/i.test(file.name)) {
    onCount(1); yield file; return;
  }
  const pdfjs = await import("pdfjs-dist");
  pdfjs.GlobalWorkerOptions.workerSrc = "/pdfjs/pdf.worker.min.mjs";
  const task = pdfjs.getDocument({
    data: new Uint8Array(await file.arrayBuffer()),
    cMapUrl: "/pdfjs/cmaps/", cMapPacked: true,
    standardFontDataUrl: "/pdfjs/standard_fonts/",
    isEvalSupported: false,
  });
  try {
    const pdf = await task.promise;
    onCount(pdf.numPages);
    for (let n = 1; n <= pdf.numPages; n++) {
      const page = await pdf.getPage(n);
      const viewport = page.getViewport({ scale: 1 });
      const scaled = page.getViewport({ scale: Math.min(3, 2000 / Math.max(viewport.width, viewport.height)) });
      const canvas = document.createElement("canvas");
      canvas.width = Math.ceil(scaled.width); canvas.height = Math.ceil(scaled.height);
      const ctx = canvas.getContext("2d");
      if (!ctx) throw new Error("לא ניתן להכין עמוד PDF");
      try {
        await page.render({ canvasContext: ctx, viewport: scaled, background: "white" }).promise;
        const blob = await new Promise<Blob>((resolve, reject) => canvas.toBlob(b => b ? resolve(b) : reject(new Error("המרת PDF נכשלה")), "image/jpeg", 0.96));
        yield new File([blob], file.name.replace(/\.pdf$/i, "") + " — עמוד " + n + ".jpg", { type: "image/jpeg" });
      } finally { page.cleanup(); canvas.width = 0; canvas.height = 0; }
    }
  } finally { await task.destroy(); }
}
'@ | Set-Content -LiteralPath (Join-Path $Source 'src/lib/pdfPages.ts') -Encoding utf8
$component=Join-Path $Source 'src/components/TranscriberApp.tsx'
$c=(Get-Content -LiteralPath $component -Raw).Replace([string][char]13,'')
$c=Replace-Required $c 'import { processPage } from "@/lib/pipeline";' @'
import { processPage } from "@/lib/pipeline";
import { openPages } from "@/lib/pdfPages";
'@
$c=Replace-Required $c '  const [dragging, setDragging] = useState(false);' @'
  const [dragging, setDragging] = useState(false);
  const [liveText, setLiveText] = useState<string[]>([]);
  const [livePages, setLivePages] = useState<string[]>([]);
  const [pageProgress, setPageProgress] = useState({ current: 0, total: 1 });
  const processingRef = useRef(false);
'@
$c=Replace-Required $c @'
      const file = fileList?.[0];
      if (!file) return;
'@ @'
      const selected = fileList?.[0];
      if (!selected || processingRef.current) return;
      processingRef.current = true;
      setLiveText([]);
      setLivePages([]);
      setPageProgress({ current: 0, total: 1 });
'@
$c=Replace-Required $c @'
      try {
        const res = await processPage(file, {
          useOcr,
          onStatus: (m, p) => setStatus({ m, p }),
        });
'@ @'
      let completed = 0;
      let total = 1;
      try {
        for await (const file of openPages(selected, n => {
          total = n; setPageProgress({ current: 0, total: n });
        })) {
        setPageProgress({ current: completed + 1, total });
        setLiveText([]);
        const res = await processPage(file, {
          useOcr,
          onStatus: (m, p) => setStatus({ m, p: Math.floor((completed + p / 100) / total * 100) }),
          onReset: () => setLiveText([]),
          onLine: l => setLiveText(prev => [...prev, l.raw]),
        });
'@
$c=Replace-Required $c '        const data = (await r.json()) as { id: number; lines: { id: number; idx: number }[] };' @'
        if (!r.ok) throw new Error("שמירת העמוד נכשלה");
        const data = (await r.json()) as { id: number; lines: { id: number; idx: number }[] };
'@
$c=Replace-Required $c @'
        setStage("editing");
        void refreshDocs();
        notify(
'@ @'
        completed++;
        setLivePages(prev => [...prev, res.lines.map(l => l.raw).join("\n")]);
        setLiveText([]);
        setStatus({ m: "עמוד נשמר", p: Math.floor(completed / total * 100) });
        void refreshDocs();
        if (completed === total) notify(
'@
$c=Replace-Required $c @'
        );
      } catch (err) {
        notify(err instanceof Error ? err.message : "שגיאה בעיבוד הדף");
        setStage("idle");
      } finally {
        setBusy(false);
        setStatus(null);
'@ @'
        );
        }
        setStage(completed ? "editing" : "idle");
      } catch (err) {
        notify(err instanceof Error ? err.message : "שגיאה בעיבוד הדף");
        setStage(completed ? "editing" : "idle");
      } finally {
        processingRef.current = false;
        setBusy(false);
        setStatus(null);
'@
$c=Replace-Required $c 'accept="image/*"' 'accept="image/*,application/pdf,.pdf"'
$c=Replace-Required $c 'JPG / PNG' 'JPG / PNG / PDF'
$c=Replace-Required $c 'גררו לכאן צילום של דף כתב יד' 'גררו לכאן תמונה או מסמך PDF'
$c=Replace-Required $c '<p className="font-medium text-slate-100">{status?.m ?? "מעבד…"}</p>' @'
              <p className="font-medium text-slate-100">{status?.m ?? "מעבד…"}</p>
              <p className="mt-2 text-sm text-slate-300">עמוד {pageProgress.current} מתוך {pageProgress.total} · {status?.p ?? 0}%</p>
              <div className="mt-4 rounded-xl border border-slate-700 bg-slate-950 p-4 text-right">
                <h3 className="mb-2 text-sm text-indigo-300">תמלול חי · {liveText.length} שורות בעמוד הנוכחי</h3>
                <pre dir="rtl" className="max-h-96 overflow-auto whitespace-pre-wrap text-base leading-relaxed text-slate-100">{[...livePages, liveText.join("\n")].filter(Boolean).join("\n\n") || "ממתין לשורה הראשונה..."}</pre>
              </div>
'@
$c=Replace-Required $c '  const fullText = useMemo(() => lines.map((l) => l.text.trim()).filter(Boolean).join("\n"), [lines]);' @'
  const fullText = useMemo(() => lines.map((l) => l.text.trim()).filter(Boolean).join("\n"), [lines]);
  const exportAllPages = useCallback(() => {
    const blob = new Blob([livePages.join("\n\n")], { type: "text/plain;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url; a.download = "תמלול-כל-העמודים.txt"; a.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }, [livePages]);
'@
$c=Replace-Required $c '<button onClick={exportText}' @'
                {livePages.length > 1 && <button onClick={exportAllPages} className="rounded-lg bg-indigo-700 px-3 py-2 text-sm text-white">ייצא את כל עמודי ה-PDF (זיהוי ראשוני)</button>}
                <button onClick={exportText}
'@
# Keep navigation from replacing the currently processing document.
$c=Replace-Required $c '    async (id: number) => {' '    async (id: number) => { if (processingRef.current) return; setLivePages([]); setLiveText([]);'
Set-Content -LiteralPath $component -Value $c -Encoding utf8
