// `<pdf-view src="/file/…" label="name.pdf">`: a PDF's pages, drawn with pdf.js. Elm puts the
// element in the page; this only draws what it's given (it decides nothing about the drive).
//
// - pdf.js is loaded the first time a PDF is shown (its own chunk), and runs its parsing in its
//   own worker, started from this release's files (the CSP's `worker-src 'self'`).
// - It reads the file a range at a time (`disableAutoFetch`, `disableStream`), and the service
//   worker serves each range from the chunks it needs, so a page fetches its part of the file,
//   not the whole of it (on-demand downloading, and the chunk cache's limits).
// - A page is drawn when it comes near the view, and its text laid over it to select and copy.
// - Nothing in the PDF runs: no scripting, no forms (XFA), no links followed (there's no
//   annotation layer).

import type { PDFDocumentLoadingTask, PDFDocumentProxy, PDFPageProxy } from 'pdfjs-dist'

type PdfJs = typeof import('pdfjs-dist')

let pdfjs: Promise<{ lib: PdfJs; worker: InstanceType<PdfJs['PDFWorker']> }> | undefined

/** pdf.js, loaded once, and one worker of its for every PDF (started once, so a PDF opened
 * offline later needs nothing more from the host). The worker is this release's file: a
 * same-origin URL, which Trusted Types and the CSP let through. */
function loadPdfJs() {
  pdfjs ??= Promise.all([import('pdfjs-dist'), import('pdfjs-dist/build/pdf.worker.min.mjs?url')]).then(([lib, url]) => {
    lib.GlobalWorkerOptions.workerSrc = url.default
    return { lib, worker: lib.PDFWorker.create({ name: 'pdf' }) }
  })
  return pdfjs
}

/** Where the build puts pdf.js's decoders for JPEG 2000 and JBIG2 images (scans), loaded only
 * when a PDF has one (`vite.config.ts`). */
const WASM_URL = '/pdfjs/'

class PdfView extends HTMLElement {
  static observedAttributes = ['src']

  #task?: PDFDocumentLoadingTask
  #doc?: PDFDocumentProxy
  #observer?: IntersectionObserver
  #resize?: ResizeObserver
  #width = 0
  #generation = 0
  #drawn = new Map<number, { width: number; cancel: () => void }>()

  connectedCallback() {
    this.tabIndex = 0
    this.setAttribute('role', 'document')
    void this.#open()
  }

  disconnectedCallback() {
    this.#close()
  }

  attributeChangedCallback(_name: string, before: string | null, after: string | null) {
    if (this.isConnected && before !== null && before !== after) void this.#open()
  }

  #close() {
    this.#generation++
    this.#observer?.disconnect()
    this.#resize?.disconnect()
    for (const page of this.#drawn.values()) page.cancel()
    this.#drawn.clear()
    void this.#task?.destroy()
    this.#task = undefined
    this.#doc = undefined
  }

  async #open() {
    this.#close()
    const generation = this.#generation
    const src = this.getAttribute('src')
    this.setAttribute('aria-label', this.getAttribute('label') ?? 'PDF')
    this.setAttribute('aria-busy', 'true')
    this.replaceChildren(note('Opening…'))
    if (!src) return
    try {
      const { lib, worker } = await loadPdfJs()
      if (generation !== this.#generation) return
      const task = lib.getDocument({
        url: src,
        worker,
        disableAutoFetch: true,
        disableStream: true,
        rangeChunkSize: 256 * 1024,
        enableXfa: false,
        useSystemFonts: true,
        wasmUrl: WASM_URL,
      })
      this.#task = task
      task.onPassword = () => {
        if (generation === this.#generation) this.replaceChildren(note('This PDF is protected with a password: download it to open it.'))
        void task.destroy()
      }
      const doc = await task.promise
      if (generation !== this.#generation) return
      this.#doc = doc
      await this.#layOut(doc, generation)
    } catch (e) {
      if (generation !== this.#generation) return
      const message = e instanceof Error ? e.message : String(e)
      if (!/password/i.test(message)) this.replaceChildren(note(`This PDF can't be shown: ${message}`, true))
    } finally {
      if (generation === this.#generation) this.removeAttribute('aria-busy')
    }
  }

  /** A box for every page, the size of the first until it's drawn (finding each page's size would
   * read every page); then each is drawn as it comes near the view. */
  async #layOut(doc: PDFDocumentProxy, generation: number) {
    const first = await doc.getPage(1)
    if (generation !== this.#generation) return
    const { width, height } = first.getViewport({ scale: 1 })
    const pages = document.createElement('div')
    pages.className = 'pdf-pages'
    for (let n = 1; n <= doc.numPages; n++) {
      const box = document.createElement('div')
      box.className = 'pdf-page'
      box.dataset.page = String(n)
      box.style.aspectRatio = `${width} / ${height}`
      box.setAttribute('aria-label', `Page ${n} of ${doc.numPages}`)
      pages.append(box)
    }
    this.replaceChildren(pages)
    this.#width = pages.clientWidth
    this.#observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const box = entry.target as HTMLElement
          const n = Number(box.dataset.page)
          if (entry.isIntersecting) void this.#draw(doc, n, box, generation)
        }
      },
      { root: this, rootMargin: '100% 0px' },
    )
    for (const box of pages.children) this.#observer.observe(box)
    // Drawn again, sharp, when the space it has changes (a wider window, say).
    let timer: ReturnType<typeof setTimeout> | undefined
    this.#resize = new ResizeObserver(() => {
      clearTimeout(timer)
      timer = setTimeout(() => {
        const now = pages.clientWidth
        if (generation !== this.#generation || Math.abs(now - this.#width) < 2) return
        this.#width = now
        for (const [n, drawn] of this.#drawn) {
          drawn.cancel()
          this.#drawn.delete(n)
          const box = pages.children[n - 1] as HTMLElement | undefined
          if (box && isNearView(box, this)) void this.#draw(doc, n, box, generation)
        }
      }, 200)
    })
    this.#resize.observe(pages)
  }

  async #draw(doc: PDFDocumentProxy, n: number, box: HTMLElement, generation: number) {
    if (this.#drawn.has(n)) return
    let cancelled = false
    const cancels: (() => void)[] = []
    this.#drawn.set(n, { width: this.#width, cancel: () => ((cancelled = true), cancels.forEach((c) => c())) })
    let page: PDFPageProxy
    try {
      page = await doc.getPage(n)
    } catch (e) {
      box.replaceChildren(note(`Page ${n} can't be shown: ${e instanceof Error ? e.message : String(e)}`, true))
      return
    }
    if (cancelled || generation !== this.#generation) return
    const natural = page.getViewport({ scale: 1 })
    const cssScale = (box.clientWidth || this.#width) / natural.width
    const viewport = page.getViewport({ scale: cssScale })
    const pixels = page.getViewport({ scale: cssScale * (window.devicePixelRatio || 1) })
    box.style.aspectRatio = `${natural.width} / ${natural.height}`
    box.style.setProperty('--total-scale-factor', String(cssScale))
    box.style.setProperty('--scale-round-x', '1px')
    box.style.setProperty('--scale-round-y', '1px')

    const canvas = document.createElement('canvas')
    canvas.width = Math.floor(pixels.width)
    canvas.height = Math.floor(pixels.height)
    const text = document.createElement('div')
    text.className = 'textLayer'
    const render = page.render({ canvas, viewport: pixels })
    cancels.push(() => render.cancel())
    try {
      await render.promise
    } catch (e) {
      if (!cancelled) box.replaceChildren(note(`Page ${n} can't be shown: ${e instanceof Error ? e.message : String(e)}`, true))
      return
    }
    if (cancelled || generation !== this.#generation) return
    box.replaceChildren(canvas, text)
    const { lib } = await loadPdfJs()
    const layer = new lib.TextLayer({ textContentSource: page.streamTextContent(), container: text, viewport })
    cancels.push(() => layer.cancel())
    await layer.render().catch(() => {})
  }
}

function note(message: string, problem = false): HTMLElement {
  const p = document.createElement('p')
  p.className = problem ? 'pdf-note problem' : 'pdf-note muted'
  p.textContent = message
  return p
}

function isNearView(box: HTMLElement, root: HTMLElement): boolean {
  const a = box.getBoundingClientRect()
  const b = root.getBoundingClientRect()
  return a.bottom >= b.top - b.height && a.top <= b.bottom + b.height
}

export function definePdfView() {
  if (!customElements.get('pdf-view')) customElements.define('pdf-view', PdfView)
}
