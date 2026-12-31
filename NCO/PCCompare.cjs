// Run locally, never upload the comment file. See V7.ja.md for arguments.
// Both renderers use Noto CJK for the geometry comparison. Neither image
// is a screenshot of a physical device.
const fs = require("node:fs"), vm=require("node:vm"), path=require("node:path");
const {execFileSync} = require("node:child_process");
const {createCanvas} = require("@napi-rs/canvas");
const [file,swift,out,...args] = process.argv.slice(2);
const ticks = args.map(Number);
const input = JSON.parse(fs.readFileSync(file,"utf8"));
const rows = input.flatMap(t=>t.comments.map(r=>({
    id:"nv:"+(r.shiroxFork||t.fork||"main")+":"+r.id, user:r.userId||"", commands:r.commands||[],
    body:r.body,time:r.vposMs/1000,postedAt:r.postedAt,premium:r.isPremium
}))).sort((a,b)=>a.time-b.time || (a.id<b.id?-1:1));
const font=(s,w,k)=>w+" "+s+"px \"Noto "+(k?"Serif":"Sans")+" CJK JP\"";
const measure = createCanvas(1,1).getContext("2d");
const ctx=vm.createContext({ncoMeasure:(text,s,w,k)=>{
    measure.font=font(s,w,k);
    return measure.measureText(text).width;
}});
for (const f of ["NCOPCBridge","niconicomments"])
    vm.runInContext(fs.readFileSync(path.join(__dirname,"../Shirox/Resources",f+".js"),"utf8"),ctx);
const N=ctx.NiconiComments;
const stage=createCanvas(1920,1080);
ctx.document={createElement:()=>createCanvas(1,1)};
const renderer=new N.internal.renderer.CanvasRenderer(stage);
N.internal.definition.initConfig.initConfig();
const fonts=N.internal.definition.config.defaultConfig.fonts;
for (const name in fonts.html5) fonts.html5[name].font='"Noto '+(name==="mincho"?"Serif":"Sans")+' CJK JP"';
function reference(list) {
    vm.runInContext("(()=>{let seed=829;Math.random=()=>((seed=Math.imul(1664525,seed)+1013904223>>>0)/4294967296)})()",ctx);
    return new N(renderer,ctx.ncoThreads(list),{format:"v1",scale:1,enableLegacyPiP:true,keepCA:false,
        config:{contextStrokeOpacity:0.35,contextLineWidth:3.5}});
}
const layout=list=>ctx.ncoLayout(JSON.stringify({rows:list,scale:1,stroke:0.35,keepCA:false}));
function predict(json) {
    const file = path.join(out,"layout-"+process.pid+".json");
    fs.writeFileSync(file,json,{mode:0o600,flag:"wx"});
    const fd=fs.openSync(file,"r");
    try {
        return JSON.parse(execFileSync(swift,ticks.map(String),{stdio:[fd,"pipe","pipe"],timeout:20000,maxBuffer:32e6})).map(f=>f.visible);
    } finally {
        fs.closeSync(fd);
        fs.unlinkSync(file);
    }
}
const map=new Map(rows.map((r,i)=>[r.id,i]));
function collect(player,tick,list) {
    const drawn=[];
    player.drawCanvas(tick,true);
    for(const c of (player.timeline[tick]||[])) {
        if(!c.image || c.invisible || c.pos.x>=1920 || c.pos.x+c.width<=0 || c.pos.y+c.height<=0 || c.pos.y>=1080) continue;
        const d=c.comment, x=N.internal.utils.getPosX;
        drawn.push([map.get(list[d.id-1].id),c.pos.x,c.pos.y,c.width,c.height,
            (x(d,d.vpos+100,player.ctx.config)-x(d,d.vpos,player.ctx.config))/100]);
    }
    return drawn;
}
function compare(a,b) {
    const ref=new Map(a.map(r=>[r[0],r]));
    let sameY=0, sameX=0, sameW=0, sameV=0, common=0, diff=0;
    for(const cur of b) {
        const r=ref.get(cur[0]);if(!r)continue;
        common++;
        if(Math.abs(r[1]-cur[1])<0.01)sameX++;
        if(Math.abs(r[2]-cur[2])<0.01)sameY++;
        if(Math.abs(r[3]-cur[3])<0.01 && Math.abs(r[4]-cur[4])<0.01)sameW++;
        if(Math.abs(r[5]-cur[5])<0.0001)sameV++;
        diff+=Math.abs(r[2]-cur[2]);
    }
    return {pc:a.length,v7:b.length,common,sameX,sameY,sameW,sameV,meanY:+(diff/Math.max(1,common)).toFixed(2)};
}
function stats(list) {
    const mask=new Uint8Array(1920*1080);
    const fixed=[];
    let intersect=0;
    for(let i=0;i<list.length;i++){
        const [id,x,y,w,h,dx]=list[i];
        if(!dx)fixed.push(Math.round(y));
        const start=Math.max(0,Math.floor(x)),end=Math.min(1920,Math.ceil(x+w));
        for(let j=Math.max(0,Math.floor(y));j<Math.min(1080,y+h);j++)mask.fill(1,1920*j+start,1920*j+end);
        for (const [,x2,y2,w2,h2] of list.slice(i+1)) {
            if(x<x2+w2 && x+w>x2 && y<y2+h2 && y+h>y2)intersect++;
        }
    }
    return {coverage:+(mask.reduce((x,y)=>x+y,0)/20736).toFixed(2),overlap:intersect,
        Y:[0,1,2,3].map(i=>list.filter(r=>Math.floor(r[2]/270)===i).length),fixed};
}
function raster(s) {
    const img=createCanvas(Math.ceil(s.width+2*s.pad),Math.ceil(s.h+2*s.pad)), c=img.getContext("2d");
    c.translate(s.pad,s.pad); c.lineJoin="round";
    if(s.background){c.fillStyle=s.background;c.fillRect(0,s.top,s.width,s.height);}
    for(const r of s.runs) {
        c.save();c.scale(r.x,r.y);c.font=font(r.size,r.weight,r.kind);c.lineWidth=r.line;
        c.strokeStyle=r.edge;c.fillStyle=r.color;
        c.strokeText(r.text,r.left,r.base);c.fillText(r.text,r.left,r.base);c.restore();
    }
    return img;
}
const ref=reference(rows);
const all=ticks.map((t,i)=>{
    const drawn=collect(ref,t,rows);
    fs.writeFileSync(path.join(out,"pc-"+t+".png"),stage.toBuffer("image/png"));
    return drawn;
});
ref.destroy();
const positions=ticks.map(()=>[]),sprites=new Map();
for(const b of new Set(ticks.flatMap(t=>{
    let a=[];for(let i=Math.floor((t-900)/800);i<=Math.floor((t+400)/800);i++)a.push(i);return a;
}))) {
    const batch=rows.filter(r=>r.time>=b*8-12 && r.time<b*8+8).slice(-2400);
    if(!batch.length)continue;
    const json=layout(batch), p=JSON.parse(json);
    const control=reference(batch);
    const predicted=predict(json);
    const metrics=[];
    for(const [i,t] of ticks.entries()) {
        const expected=collect(control,t,batch).filter(r=>Math.floor(rows[r[0]].time/8)===b);
        const subset=predicted[i].filter(r=>Math.floor(batch[r[0]].time/8)===b)
            .map(r=>[map.get(batch[r[0]].id),...r.slice(1)]);
        if(subset.length||expected.length)metrics.push(compare(expected,subset));
        positions[i].push(...subset);
    }
    if(metrics.length) console.log("same window",b,JSON.stringify(metrics));
    for(const s of p.sprites) if(Math.floor(batch[s.index].time/8)===b) sprites.set(map.get(batch[s.index].id),s);
    control.destroy();
}
for(const [i,t] of ticks.entries()){
    const list=positions[i].sort((a,b)=>a[0]-b[0]);
    const app=createCanvas(1920,1080),c=app.getContext("2d");
    for(const [id,x,y] of list) {
        const s=sprites.get(id);c.globalAlpha=s.alpha;c.drawImage(raster(s),x-s.pad,y-s.top-s.pad);
    }
    fs.writeFileSync(path.join(out,"v7-"+t+".png"),app.toBuffer("image/png"));
    console.log(t,JSON.stringify(compare(all[i],list)),JSON.stringify(stats(all[i])),JSON.stringify(stats(list)));
}
console.log("posts",rows.length,"unique",map.size);

// Separate, off-screen texture benchmark. Timings of the posts in the
// playback test above never change. Here coordinates are stress test slots.
if (process.env.NCO_BENCH==="1") {
    const real=rows.filter(r=>/[ぁ-んァ-ヶ一-龠]/.test(r.body)).slice(0,1050);
    const start=performance.now();
    const test=JSON.parse(layout(real));
    const gen=performance.now();
    const textures=test.sprites.slice(0,1000).map(raster);
    const finish=performance.now();
    if(textures.length!==1000) throw Error("Need 1,000 distinct Japanese posts");
    console.log("japanese",real.length,"layout_ms",Math.round(gen-start),"raster_ms",Math.round(finish-gen));
    for (const count of [100,200,300,500,1000]) {
        const canvas=createCanvas(960,540),c=canvas.getContext("2d");
        c.globalAlpha=.9;
        const samples=[];
        for(let i=0;i<64;i++){
            const start=performance.now();
            c.clearRect(0,0,960,540);
            for(let j=0;j<count;j++) {
                const tex=textures[j];
                const x=(j*317+1750-3*i)%1360-400, y=(47*j)%510;
                c.drawImage(tex,x,y,tex.width/2,tex.height/2);
            }
            c.getImageData(0,0,1,1);
            if(i>=4)samples.push(performance.now()-start);
        }
        samples.sort((a,b)=>a-b);
        console.log("Japanese texture bench",count,"mean_ms",(samples.reduce((a,b)=>a+b)/60).toFixed(2),"p95_ms",samples[56].toFixed(2));
    }
}
