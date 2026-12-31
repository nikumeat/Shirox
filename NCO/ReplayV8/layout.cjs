// Local only. The working directory is a private, temporary directory.
const fs = require("node:fs"), vm = require("node:vm"), path = require("node:path");
const {createCanvas} = require("@napi-rs/canvas");
const measure = createCanvas(1,1).getContext("2d");
const ctx = vm.createContext({ncoMeasure(text,size,weight,kind) {
    measure.font = weight+" "+size+"px \"Noto "+(kind?"Serif":"Sans")+" CJK JP\"";
    return measure.measureText(text).width;
}});
for (const lib of ["NCOPCBridge","niconicomments"]) {
    vm.runInContext(fs.readFileSync(path.join(__dirname,"../../Shirox/Resources",lib+".js"),"utf8"),ctx);
}
const input = JSON.parse(fs.readFileSync(process.argv[2],"utf8"));
const rows = input.flatMap(t=>t.comments.map(r=>({
    id:"nv:"+(r.shiroxFork||t.fork||"main")+":"+r.id,commands:r.commands||[],
    body:r.body,user:r.userId||"",time:r.vposMs/1000,postedAt:r.postedAt,premium:r.isPremium
}))).sort((a,b)=>a.time-b.time||(a.id<b.id?-1:1));
if (!rows.length || new Set(rows.map(r=>r.id)).size!==rows.length) throw Error("Expected unique posts");
fs.writeFileSync("rows.json",JSON.stringify(rows),{mode:0o600});
fs.mkdirSync("plans",{mode:0o700});
let n=0,maxMs=0,ms=0;
const buckets = new Set(rows.map(r=>Math.floor(r.time/8)));
for(const b of buckets) {
    const start=performance.now();
    const batch=rows.filter(r=>r.time>=b*8-12 && r.time<b*8+8);
    if (batch.length>2400) throw Error("This comparison requires a single batch per segment");
    const plan=JSON.parse(ctx.ncoLayout(JSON.stringify({rows:batch,scale:1,stroke:.35,keepCA:false})));
    plan.sprites=plan.sprites.filter(s=>s.v>=b*800 && s.v<b*800+800);
    n+=plan.sprites.length;
    fs.writeFileSync("plans/"+b+".json",JSON.stringify(plan),{mode:0o600});
    const dt=performance.now()-start;
    maxMs=Math.max(maxMs,dt);ms+=dt;
}
console.log("posts",rows.length,"sprites",n,"max cohort ms",maxMs,"sum ms",ms);
