// Local renderer adapter for the unmodified comment-zouryou 8.1 bundle.
// JavaScriptCore has no DOM. No network, login state or extension runtime.
if (typeof window === "undefined") globalThis.window = globalThis;
if (typeof navigator === "undefined") globalThis.navigator = {userAgent:"Windows NT 10.0"};
if (typeof HTMLCanvasElement === "undefined") globalThis.HTMLCanvasElement = class {};
if (typeof performance === "undefined") globalThis.performance = {now:Date.now};
if (typeof console === "undefined") globalThis.console = {log(){},warn(){},error(){},debug(){}};
if (typeof setTimeout === "undefined") {
    globalThis.setTimeout = () => 0;
    globalThis.clearTimeout = () => {};
}

class NCODisplayList {
    constructor(pad = 0) {
        this.rendererName = "CoreText";
        this.pad = pad;
        this.runs = [];
        this.s = {x:1,y:1};
        this.stack = [];
        this.setSize(1920,1080);
    }
    save() { this.stack.push({...this.s}); }
    restore() { this.s = this.stack.pop(); }
    getCanvas(pad) { return new NCODisplayList(pad); }
    getSize() { return {width:this.w,height:this.h}; }
    setSize(w,h) { this.w = w; this.h = h; }
    setScale(x,y=x) { this.s.x = x; this.s.y = y; }
    setLineWidth(w) { this.s.line = w; }
    setStrokeStyle(c) { this.s.edge = c; }
    setFillStyle(c) { this.s.color = c; }
    setFont(css) {
        const match = /(?:(\d+)\s+)?([\d.]+)px/.exec(css);
        this.s.size = +match[2];
        this.s.weight = +(match[1] || 400);
        this.s.kind = /mincho|明朝|游明|simsun/i.test(css) ? 1 : 0;
    }
    measureText(text) {
        return {width:ncoMeasure(text,this.s.size,this.s.weight,this.s.kind)};
    }
    measureTextAtDrawScale(text) { return this.measureText(text); }
    strokeText() {} // stroke and fill use identical runs
    fillText(text,x,y) {
        if (text) this.runs.push({...this.s,text,left:x,base:y});
    }
    clearRect() {}
    flush() {}
    destroy() {}
}

function ncoThreads(rows) {
    const groups = new Map();
    rows.forEach((r,i) => {
        const fork = r.id.startsWith("nv:owner:") ? "owner" : r.id.startsWith("nv:easy:") ? "easy" : "main";
        if (!groups.has(fork)) groups.set(fork,[]);
        // v6 caches without a date use the HTML5 renderer. Renderer-only
        // fields never go back to SQLite, the API or JSON exports.
        groups.get(fork).push({
            id:r.id,no:i+1,body:r.body,commands:r.commands.slice(),userId:r.user,
            vposMs:Math.round(r.time*1000),postedAt:r.postedAt || "2020-01-01T00:00:00Z",
            isPremium:r.premium ?? r.commands.some(x=>/^#[0-9a-f]{6}$/i.test(x)),
            score:0,nicoruCount:0,nicoruId:null,source:"",isMyPost:false
        });
    });
    return Array.from(groups,([fork,comments],id)=>({id,fork,commentCount:comments.length,comments}));
}

function ncoLayout(input) {
    const {rows,scale,stroke,keepCA} = JSON.parse(input);
    const saved = Math.random;
    let seed = 829;
    Math.random = () => ((seed = Math.imul(1664525,seed)+1013904223 >>> 0)/4294967296);
    let player;
    try {
        player = new NiconiComments(new NCODisplayList(),ncoThreads(rows),{
            enableLegacyPiP:true,scale,keepCA,lazy:false,format:"v1",
            config:{contextStrokeOpacity:stroke,contextLineWidth:3.5}
        });
        const utils = NiconiComments.internal.utils;
        const {config,nicoScripts,rangeCache} = player.ctx;
        const sprites = [];
        for (const c of player.comments) {
            const d = c.comment;
            if (c.invisible || !(c.width>0 && c.height>0)) continue;
            const image = c.getTextImage();
            if (!image || !image.runs.length) continue;
            const moving = d.loc === "naka";
            const x = utils.getPosX(d,d.vpos,config);
            const end = d.long + (moving ? 125 : 0);
            const start = moving ? Math.round(-288/((1632+d.width)/(d.long+125)))-100 : 0;
            const top = c.getTextImageBounds && !(d.owner && d.resizedX) ? c.getTextImageBounds().paddingTop : 0;
            const item = {
                index:d.id-1,v:d.vpos,start,end,x,dx:(utils.getPosX(d,d.vpos+100,config)-x)/100,
                y:d.loc==="shita"?config.canvasHeight-c.posY-d.height:c.posY,
                width:d.width,height:d.height,h:image.h,top,pad:image.pad,
                alpha:d.opacity ?? (d._live ? config.contextFillLiveOpacity : 1),
                background:d.fillColor,border:d.wakuColor,owner:d.owner,runs:image.runs
            };
            sprites.push(item);
        }
        const events = [];
        if (sprites.length && (nicoScripts.reverse?.length || nicoScripts.ban?.length)) {
            let mask = 0;
            const lo = Math.min(...sprites.map(s=>s.v+s.start));
            const hi = Math.max(...sprites.map(s=>s.v+s.end));
            for (let t=lo; t<=hi; ++t) {
                const state = (utils.isBanActive(t,nicoScripts,rangeCache)?1:0) |
                    (utils.isReverseActive(t,false,nicoScripts,rangeCache)?2:0) |
                    (utils.isReverseActive(t,true,nicoScripts,rangeCache)?4:0);
                if (state!==mask) { events.push([t,state]); mask=state; }
            }
        }
        return JSON.stringify({sprites,events});
    } finally {
        Math.random = saved;
        player?.destroy();
    }
}
