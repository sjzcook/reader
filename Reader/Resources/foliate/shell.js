// 墨读 · foliate-js 宿主脚本
//
// 职责：
// - 用 zip.js 的 HttpReader + Range 请求打开 EPUB，按需解压，避免整本进内存
// - 把 foliate-view 的渲染事件转成 WKWebView 消息桥
// - 接收原生侧下发的排版 CSS / 翻页方式 / 跳转指令
//
// 与原生侧的协议见 README「Foliate 渲染引擎」一节。

import './view.js'
import { EPUB } from './epub.js'

const MAX_SECTION_BYTES_DEFAULT = 24 * 1024 * 1024
const READY = 'ready'

// MARK: - 消息桥

const bridge = {
    post(type, payload = {}) {
        const message = { type, ...payload }
        try {
            const handler = window.webkit?.messageHandlers?.modu
            if (handler) handler.postMessage(message)
            else console.log('[bridge]', message)
        } catch (error) {
            console.error('[bridge] post failed', error)
        }
    },
}

window.addEventListener('error', event => {
    bridge.post('error', { message: String(event.message || event.error || 'unknown error') })
})
window.addEventListener('unhandledrejection', event => {
    bridge.post('error', { message: String(event.reason?.message || event.reason || 'unhandled rejection') })
})

// MARK: - 状态

let view = null
let book = null
let zipReader = null
const layout = { flow: 'paginated', columns: 1, maxInlineSize: 390, gap: 7, verticalMargin: 0, pageTurn: 'slide' }

// MARK: - SHA-1（IDPF / Adobe 字体混淆需要用；自定义 scheme / 非安全上下文里没有 crypto.subtle）

const sha1 = value => {
    const bytes = new TextEncoder().encode(value)
    const length = bytes.length
    const total = Math.ceil((length + 9) / 64) * 64
    const padded = new Uint8Array(total)
    padded.set(bytes)
    padded[length] = 0x80
    const dataView = new DataView(padded.buffer)
    dataView.setUint32(total - 8, Math.floor(length * 8 / 0x100000000), false)
    dataView.setUint32(total - 4, (length * 8) >>> 0, false)

    let h0 = 0x67452301
    let h1 = 0xEFCDAB89
    let h2 = 0x98BADCFE
    let h3 = 0x10325476
    let h4 = 0xC3D2E1F0
    const words = new Uint32Array(80)

    for (let offset = 0; offset < total; offset += 64) {
        for (let i = 0; i < 16; i++) words[i] = dataView.getUint32(offset + i * 4, false)
        for (let i = 16; i < 80; i++) {
            const w = words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16]
            words[i] = ((w << 1) | (w >>> 31)) >>> 0
        }
        let a = h0, b = h1, c = h2, d = h3, e = h4
        for (let i = 0; i < 80; i++) {
            let f, k
            if (i < 20) { f = (b & c) | (~b & d); k = 0x5A827999 }
            else if (i < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1 }
            else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC }
            else { f = b ^ c ^ d; k = 0xCA62C1D6 }
            const temp = ((((a << 5) | (a >>> 27)) >>> 0) + f + e + k + words[i]) >>> 0
            e = d
            d = c
            c = (((b << 30) | (b >>> 2)) >>> 0)
            b = a
            a = temp
        }
        h0 = (h0 + a) >>> 0
        h1 = (h1 + b) >>> 0
        h2 = (h2 + c) >>> 0
        h3 = (h3 + d) >>> 0
        h4 = (h4 + e) >>> 0
    }

    const output = new Uint8Array(20)
    const out = new DataView(output.buffer)
    ;[h0, h1, h2, h3, h4].forEach((value, index) => out.setUint32(index * 4, value, false))
    return output
}

// MARK: - 安全：剥掉书里的脚本

// iframe 带 `allow-same-origin allow-scripts`（WebKit bug 218086 要求 allow-scripts），
// 沙箱等于没用。父页面的 <meta> CSP 不保证继承进 blob: 文档，所以加载时再剥一遍。
const sanitize = html => html
    .replace(/<script\b[^>]*>[\s\S]*?<\/script\s*>/gi, '')
    .replace(/<script\b[^>]*\/>/gi, '')
    .replace(/<(iframe|object|embed)\b[^>]*>[\s\S]*?<\/\1\s*>/gi, '')
    .replace(/<(iframe|object|embed)\b[^>]*\/?>/gi, '')
    .replace(/\son[a-z]+\s*=\s*"[^"]*"/gi, '')
    .replace(/\son[a-z]+\s*=\s*'[^']*'/gi, '')
    .replace(/\son[a-z]+\s*=\s*[^\s>]+/gi, '')
    .replace(/\b(href|src)\s*=\s*(["'])\s*javascript:[^"']*\2/gi, '$1=$2#$2')

const sanitizeBookResources = target => {
    if (!target?.addEventListener) return
    target.addEventListener('data', event => {
        const type = String(event.detail?.type || '')
        if (!/html|xhtml|xml|svg/i.test(type)) return
        const current = event.detail.data
        const clean = value => typeof value === 'string' ? sanitize(value) : value
        event.detail.data = current && typeof current.then === 'function'
            ? current.then(clean)
            : clean(current)
    })
}

// MARK: - 打开书籍（Range + zip.js）

const configureZip = () => {
    const zip = globalThis.zip
    if (!zip) throw new Error('zip.js 未加载（vendor/libzip.js）')
    zip.configure({ useWebWorkers: false })
    return zip
}

const makeBookFromURL = async (url, maxSectionBytes) => {
    const zip = configureZip()
    const httpReader = new zip.HttpReader(url, { useRangeHeader: true })
    const reader = new zip.ZipReader(httpReader)
    const entries = await reader.getEntries()
    const files = new Map(entries.map(entry => [entry.filename, entry]))

    const loadText = async name => {
        const entry = files.get(name)
        return entry ? entry.getData(new zip.TextWriter()) : null
    }
    const loadBlob = name => {
        const entry = files.get(name)
        return entry ? entry.getData(new zip.BlobWriter()) : null
    }
    const getSize = name => files.get(name)?.uncompressedSize ?? 0

    const epub = await new EPUB({ loadText, loadBlob, getSize, sha1 }).init()

    // OOM 的第一道闸：单章（一个 spine XHTML 解压后）过大就不进 foliate，
    // 交给原生侧回退 Readium。整本多大没关系，Range 只取当前章。
    const sizes = (epub.sections || []).map(section => section?.size ?? 0)
    const largest = sizes.reduce((max, size) => Math.max(max, size), 0)
    if (largest > maxSectionBytes) {
        const readable = largest >= 1048576
            ? `${(largest / 1048576).toFixed(1)} MB`
            : `${Math.max(1, Math.ceil(largest / 1024))} KB`
        const error = new Error(`单章解压后 ${readable}，超过单章上限`)
        error.code = 'section_too_large'
        error.size = largest
        throw error
    }

    return { epub, reader }
}

// MARK: - 排版

const applyLayout = next => {
    if (!view?.renderer) return
    Object.assign(layout, next || {})
    view.renderer.setAttribute('flow', layout.flow)
    view.renderer.setAttribute('max-column-count', String(layout.columns))
    view.renderer.setAttribute('max-inline-size', `${Math.max(1, Math.round(layout.maxInlineSize))}px`)
    view.renderer.setAttribute('gap', `${layout.gap}%`)
    const margin = Number.isFinite(layout.verticalMargin) ? Math.max(0, Math.round(layout.verticalMargin)) : 0
    view.renderer.setAttribute('margin', `${margin}px`)
}

const applyStyles = css => {
    view?.renderer?.setStyles?.(typeof css === 'string' ? css : '')
}

// MARK: - 目录

const flattenTOC = (items, level = 0, output = []) => {
    for (const item of items || []) {
        if (!item) continue
        let label = item.label
        if (label && typeof label === 'object') label = Object.values(label)[0]
        output.push({ label: String(label ?? ''), href: String(item.href ?? ''), level })
        flattenTOC(item.subitems, level + 1, output)
    }
    return output
}

// MARK: - 手势

const postRelocate = detail => {
    bridge.post('relocate', {
        cfi: detail.cfi || null,
        fraction: Number.isFinite(detail.fraction) ? detail.fraction : 0,
        index: detail.section?.current ?? 0,
        tocLabel: detail.tocItem?.label ?? null,
    })
}

const attachDocument = doc => {
    const win = doc.defaultView
    if (!win) return
    let frame = null
    try { frame = win.frameElement } catch (error) { frame = null }
    let touchStart = null
    // 仿真模式下横向滑动由原生播放动画，滑动后浏览器可能还会补一个 click，
    // 用一个短暂的时间窗把它吞掉，避免一次手势翻两页。
    const interaction = { suppressClickUntil: 0 }

    const pageTurn = direction => {
        if (layout.flow === 'scrolled') return
        // 仿真翻页由原生截屏 + Core Animation 播放，这里只把方向交回去。
        // 连续点击/滑动由原生侧加锁，避免一次手势翻两页。
        if (layout.pageTurn === 'curl') {
            bridge.post('turn', { direction })
            return
        }
        const action = direction > 0 ? view.goRight.bind(view) : view.goLeft.bind(view)
        Promise.resolve(action()).catch(error => console.warn('page turn failed', error))
    }

    doc.addEventListener('click', event => {
        if (Date.now() < interaction.suppressClickUntil) {
            interaction.suppressClickUntil = 0
            event.preventDefault()
            event.stopImmediatePropagation()
            return
        }
        const target = event.target
        if (target?.closest?.('a, button, input, textarea, select, [contenteditable]')) return
        const selection = win.getSelection?.()
        if (selection && !selection.isCollapsed) return
        // 注意：iframe 在分页模式下会被拉宽到「整节所有页」，所以不能拿 iframe 的
        // innerWidth 当分母；要换算成「在宿主视口里的 x 比例」。
        const rect = frame?.getBoundingClientRect?.() ?? null
        const ratio = rect
            ? (rect.left + event.clientX) / Math.max(window.innerWidth, 1)
            : event.clientX / Math.max(win.innerWidth, 1)
        if (layout.flow !== 'scrolled' && ratio < 0.25) pageTurn(-1)
        else if (layout.flow !== 'scrolled' && ratio > 0.75) pageTurn(1)
        else bridge.post('tap', { zone: 'center' })
    }, true)

    doc.addEventListener('touchstart', event => {
        if (event.touches.length !== 1) { touchStart = null; return }
        touchStart = { x: event.touches[0].clientX, y: event.touches[0].clientY, time: Date.now() }
    }, { passive: true })

    doc.addEventListener('touchend', event => {
        const start = touchStart
        touchStart = null
        if (!start || layout.flow === 'scrolled') return
        // 仿真模式的滑动已经由下面的捕获阶段处理，这里不再重复翻页。
        if (layout.pageTurn === 'curl') return
        if (Date.now() - start.time > 500) return
        const touch = event.changedTouches[0]
        if (!touch) return
        const dx = touch.clientX - start.x
        const dy = touch.clientY - start.y
        if (Math.abs(dx) < 50 || Math.abs(dy) > 60) return
        const selection = win.getSelection?.()
        if (selection && !selection.isCollapsed) return
        // 向右滑 = 上一页（iBooks 的习惯），方向交给 view.goLeft/goRight 处理 RTL。
        pageTurn(dx > 0 ? -1 : 1)
    }, { passive: true })

    // 仿真模式：必须在 foliate paginator 的 touchmove 之前拦下横向滑动，
    // 否则它会自己把内容滚到下一页，原生再翻一次就变成一次手势翻两页。
    // 捕获阶段 + stopImmediatePropagation 能同时挡住 paginator 的滚动和平移模式下的
    // 浏览器默认行为。
    doc.addEventListener('touchmove', event => {
        if (layout.flow === 'scrolled' || layout.pageTurn !== 'curl') return
        const start = touchStart
        if (!start || event.touches.length !== 1) return
        const touch = event.touches[0]
        const dx = touch.clientX - start.x
        const dy = touch.clientY - start.y
        if (Math.abs(dx) < 8 || Math.abs(dx) < Math.abs(dy) * 1.1) return
        const selection = win.getSelection?.()
        if (selection && !selection.isCollapsed) return
        event.preventDefault()
        event.stopImmediatePropagation()
        // 记录方向：向右滑 = 上一页。
        start.swiped = dx > 0 ? -1 : 1
    }, { passive: false, capture: true })

    doc.addEventListener('touchend', event => {
        if (layout.flow === 'scrolled' || layout.pageTurn !== 'curl') return
        const start = touchStart
        touchStart = null
        if (!start?.swiped) return
        event.preventDefault()
        event.stopImmediatePropagation()
        interaction.suppressClickUntil = Date.now() + 400
        pageTurn(start.swiped)
    }, { passive: false, capture: true })
}

// MARK: - 对外 API

const closeBook = () => {
    try { view?.close() } catch (error) { console.warn(error) }
    try { view?.remove() } catch (error) { console.warn(error) }
    view = null
    book = null
    try { zipReader?.close?.() } catch (error) { console.warn(error) }
    zipReader = null
}

const openBook = async (url, options = {}) => {
    closeBook()
    const maxSectionBytes = Number(options.maxSectionBytes) || MAX_SECTION_BYTES_DEFAULT

    try {
        const opened = await makeBookFromURL(url, maxSectionBytes)
        book = opened.epub
        zipReader = opened.reader
    } catch (error) {
        return { ok: false, code: error.code || 'open_failed', message: String(error.message || error) }
    }

    sanitizeBookResources(book.transformTarget)

    const element = document.createElement('foliate-view')
    document.body.replaceChildren(element)
    await element.open(book)
    view = element

    view.addEventListener('relocate', event => postRelocate(event.detail || {}))
    view.addEventListener('load', event => attachDocument(event.detail?.doc))
    view.addEventListener('external-link', event => {
        event.preventDefault?.()
        bridge.post('external-link', { href: event.detail?.href || '' })
    })

    applyLayout(options.layout)
    applyStyles(options.css)

    const last = options.lastLocation
    let restored = false
    if (last && typeof last === 'string') {
        try {
            await view.init({ lastLocation: last, showTextStart: true })
            restored = true
        } catch (error) {
            console.warn('restore by CFI failed', error)
        }
    }
    if (!restored) {
        await view.init({ showTextStart: true })
        const fraction = typeof last === 'object' ? Number(last?.fraction) : NaN
        if (Number.isFinite(fraction)) {
            try { await view.goToFraction(fraction) } catch (error) { console.warn(error) }
        }
    }

    return {
        ok: true,
        fixedLayout: Boolean(view.isFixedLayout),
        toc: flattenTOC(book.toc),
    }
}

const getLocation = () => {
    const current = view?.lastLocation
    if (!current) return null
    return {
        cfi: current.cfi || null,
        fraction: Number.isFinite(current.fraction) ? current.fraction : 0,
        index: current.section?.current ?? 0,
        tocLabel: current.tocItem?.label ?? null,
    }
}

// 原生侧收到 `turn` 消息后调用：不播放 Web 侧动画，只做一次瞬时翻页，
// 返回值告诉原生这次是否真的翻到了新位置（书首/书尾返回 false）。
const turnPage = async direction => {
    if (!view || layout.flow === 'scrolled') return false
    // 位置键要同时覆盖流式分页（page/containerPosition）和固定版式
    // （renderer.position），否则固版横屏左右页互换时 lastLocation 不变，
    // 会被误判成「没有翻页」而撤掉原生翻页动画。
    const positionKey = () => {
        const current = view.lastLocation
        const renderer = view.renderer
        const parts = [
            current?.cfi,
            current?.fraction,
            current?.section?.current,
            current?.section?.total,
        ]
        if (renderer && 'position' in renderer) parts.push(renderer.position)
        else if (renderer && 'page' in renderer) {
            parts.push(renderer.page, renderer.pages, renderer.containerPosition)
        }
        return parts.join('|')
    }

    const beforeKey = positionKey()
    const action = direction > 0 ? view.goRight.bind(view) : view.goLeft.bind(view)
    try {
        await action()
    } catch (error) {
        console.warn('page turn failed', error)
        return false
    }
    return positionKey() !== beforeKey
}

globalThis.modu = {
    openBook,
    getLocation,
    getTOC: () => flattenTOC(book?.toc),
    setAppearance: (css, nextLayout) => { applyStyles(css); applyLayout(nextLayout) },
    goTo: target => view ? view.goTo(target) : Promise.resolve(),
    goToFraction: fraction => view ? view.goToFraction(fraction) : Promise.resolve(),
    next: () => view ? view.next() : Promise.resolve(),
    prev: () => view ? view.prev() : Promise.resolve(),
    turnPage,
    close: closeBook,
}

bridge.post(READY)
