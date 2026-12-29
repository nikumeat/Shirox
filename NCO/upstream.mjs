// Run against the reviewed NCOverlay checkout + unpacked @midra/nco-utils.
// Node 24+, curl. No browser data, cookies or response bodies on disk.
import { readFileSync } from "node:fs"
import { stripTypeScriptTypes } from "node:module"
import { spawnSync } from "node:child_process"
import { resolve } from "node:path"
import { pathToFileURL } from "node:url"

const root = resolve(process.argv[2] ?? "../NCOverlay")
const utils = resolve(process.argv[3] ?? "../nco/package")
const video = process.argv[4] ?? "so32488250"
if (!/^so[0-9]+$/.test(video)) throw Error("pass a channel video ID")
const ts = file => readFileSync(root + "/src/" + file + ".ts", "utf8")
const api = file => import(pathToFileURL(utils + "/dist/api/services/niconico/" + file + "/index.js").href)
const {watch} = await api("watch")
const {threads} = await api("threads")
const {setLoggerLevels} = await import(pathToFileURL(utils + "/dist/common/logger.js").href)
setLoggerLevels({verbose:false, info:false, warnings:false, errors:false})

// Only replace the browser transport. JSON request data is piped over stdin.
globalThis.fetch = async (url, opts={}) => {
  const dest = new URL(url)
  if (dest.hostname === "snapshot.search.nicovideo.jp") await new Promise(r=>setTimeout(r,1200))
  if (dest.protocol !== "https:" || !dest.hostname.endsWith(".nicovideo.jp")) throw Error("unexpected host")
  const args = ["-q","--silent","--max-time","40","-H","Accept-Language: ja-JP"]
  for (const [k,v] of Object.entries(opts.headers ?? {})) args.push("-H", k + ": " + v)
  if (opts.body) args.push("-H","Content-Type: text/plain;charset=UTF-8","--data-binary","@-")
  const response = spawnSync("curl", [...args, dest.href], {input:opts.body, maxBuffer: 24000000})
  if (response.status !== 0) throw Error("network failure")
  let json
  try { json = JSON.parse(response.stdout) } catch { throw Error("invalid response") }
  console.log(dest.pathname,"HTTP/API",Number(json.meta?.status), ["INVALID_TOKEN","EXPIRED_TOKEN"].includes(json.meta?.errorCode) ? json.meta.errorCode : "")
  return {json: async()=>json}
}
// Bind the extension's message proxy to its actual library. Keep all selection,
// iteration, thread filtering and viewer NG logic in the upstream TS functions.
const constants = ts("constants/index").match(/export const KAWAII_REGEXP = new RegExp\([\s\S]*?\n\)/)[0]
const files = ["filterNvComment","applyNgSetting","extractNgSettings","getNiconicoComment"]
const src = [constants,ts("utils/sleep"),...files.map(file=>ts("utils/api/niconico/"+file))].join("\n")
const code = stripTypeScriptTypes(src).replace(/^import .*$/gm,"").replace(/^export /gm,"")
const get = new Function("settings","ncoApiProxy",code+"\nreturn getNiconicoComment")
  ({get:async()=>[false,1]}, {niconico:{watch,threads}})
if (process.argv.includes("--auto")) {
  const {niconico} = await import(pathToFileURL(utils + "/dist/search/services/niconico.js").href)
  const found = await niconico({
    input:"ポプテピピック #1「出会い」", duration:1422, userAgent:"Shirox-NCOverlay",
    targets:{official:true,danime:true,chapter:true,szbh:false}
  })
  const ids = new Set()
  for (const [kind,rows] of Object.entries(found)) {
    for (const item of rows) {
      if (!/^so[0-9]+$/.test(item.contentId)) throw Error("unexpected candidate")
      await new Promise(r=>setTimeout(r,1200))
      const fetched = await get(item.contentId)
      if (!fetched) throw Error("upstream fetch failed")
      const posts = fetched.threads.flatMap(t=>t.comments)
      console.log(kind,item.contentId,posts.length)
      for (const c of posts) ids.add(c.id)
    }
  }
  console.log("upstream auto sources, unique",ids.size)
  process.exitCode = ids.size ? 0 : 1
} else {
  const response = await get(video)
  if (!response) throw Error("upstream fetch failed")
  const {watchResponse, threads: result} = response
  const ids = new Set(result.flatMap(t=>t.comments.map(c=>c.id)))
  console.log("upstream anonymous", video, watchResponse.data.video.count.comment, [...result.map(t=>[t.fork,t.comments.length])], "unique",ids.size)
  if (process.argv.includes("--history")) {
    const main = result.filter(t=>t.fork==="main").sort((a,b)=>b.commentCount-a.commentCount)[0]
    const when = Math.floor(Date.parse(main.comments[0].postedAt)/1000)
    await new Promise(r=>setTimeout(r,1600))
    const previous = await threads(watchResponse, {when})
    console.log("when-only",previous?.threads?.map(t=>t.comments.length) ?? "rejected")
  }
}
