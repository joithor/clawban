import Foundation

/// Wraps a canvas's HTML for display: a Content-Security-Policy that blocks every network request (the page can
/// only read what Clawban hands it), the app's theme (light or dark) as CSS, and the `clawban` runtime (live board data,
/// Grafana queries, small SVG charts and diagrams).
enum CanvasHTML {
    static let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
        + "img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; form-action 'none'; base-uri 'none'"

    /// The full document the web view loads.
    static func document(for html: String, palette: ThemePalette = .classic) -> String {
        inject("<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
            + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
            + "<style id=\"clawban-theme\">\(css(for: palette))</style><script id=\"clawban-runtime\">\(runtime)</script>"
            + "<script id=\"clawban-readable\">\(readabilityGuard)</script>", into: html)
    }

    /// A page an agent rendered in the chat (T3's `html_render`): its own styling, only the network block added.
    static func plainDocument(for html: String) -> String {
        inject("<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">", into: html)
    }

    /// A page an agent drew for an Inbox item: the app's active theme (its `.card`, `.grid`, `.badge` classes) and the
    /// network block, tightened for the small tray. No runtime, no board data.
    static func inboxDocument(for html: String, palette: ThemePalette = .classic) -> String {
        inject("<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
            + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
            + "<style id=\"clawban-theme\">\(css(for: palette))body{padding:8px 10px 10px;max-width:none}</style>"
            + "<script id=\"clawban-readable\">\(readabilityGuard)</script>", into: html)
    }

    // Ours goes first in <head>, so the policy is in force before anything of the page's own.
    private static func inject(_ head: String, into html: String) -> String {
        if let open = html.range(of: "<head", options: .caseInsensitive),
           let close = html[open.upperBound...].firstIndex(of: ">") {
            let at = html.index(after: close)
            return String(html[..<at]) + head + String(html[at...])
        }
        if let open = html.range(of: "<html", options: .caseInsensitive),
           let close = html[open.upperBound...].firstIndex(of: ">") {
            let at = html.index(after: close)
            return String(html[..<at]) + "<head>" + head + "</head>" + String(html[at...])
        }
        return "<!doctype html><html><head>\(head)</head><body>\(html)</body></html>"
    }

    static var css: String { css(for: .classic) }

    static func css(for p: ThemePalette) -> String {
        let scheme = p.isDark ? "dark" : "light"
        let ink = p.isDark ? "255,255,255" : "0,0,0"
        let subtle = "rgba(\(ink),.\(p.isDark ? "07" : "06"))"
        let barBg = "rgba(\(ink),.\(p.isDark ? "08" : "09"))"
        return """
        :root{color-scheme:\(scheme);--bg:\(p.columnColor.cssString);--panel:\(p.cardColor.cssString);--panel2:\(p.cardHoverColor.cssString);--line:\(p.hairlineColor.cssString);--line2:\(p.hairlineStrongColor.cssString);
        --text:\(p.textColor.cssString);--dim:\(p.textDimColor.cssString);--faint:\(p.textFaintColor.cssString);
        --accent:\(p.accentColor.cssString);--blue:\(p.blueColor.cssString);--indigo:\(p.indigoColor.cssString);--amber:\(p.amberColor.cssString);--green:\(p.greenColor.cssString);--purple:\(p.purpleColor.cssString);--red:\(p.redColor.cssString);--cyan:\(p.cyanColor.cssString);
        --subtle:\(subtle);--code-bg:\(p.codeBackgroundColor.cssString);
        --font:-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;--mono:ui-monospace,"SF Mono",Menlo,monospace}
        *{box-sizing:border-box}
        html,body{margin:0;background:var(--bg);color:var(--text);font:13px/1.5 var(--font);-webkit-font-smoothing:antialiased}
        body{padding:18px 20px 40px;max-width:1100px;margin:0 auto}
        h1{font-size:20px;margin:0 0 4px;font-weight:650}h2{font-size:14px;margin:26px 0 10px;font-weight:650;color:var(--text)}
        h3{font-size:12px;margin:0 0 6px;font-weight:600;color:var(--dim);text-transform:uppercase;letter-spacing:.04em}
        p{margin:0 0 10px}a{color:var(--accent);text-decoration:none}a:hover{text-decoration:underline}
        code,pre{font-family:var(--mono);font-size:12px}code{background:var(--subtle);padding:1px 5px;border-radius:4px}
        pre{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:10px 12px;overflow:auto}
        .dim{color:var(--dim)}.faint{color:var(--faint)}.mono{font-family:var(--mono)}
        .grid{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(200px,1fr))}
        .row{display:flex;gap:12px;align-items:center;flex-wrap:wrap}
        .card{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:12px 14px}
        .kpi{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:12px 14px}
        .kpi .v{font-size:26px;font-weight:650;line-height:1.1}.kpi .l{font-size:11px;color:var(--dim);margin-top:4px}
        .badge{display:inline-block;font-size:11px;font-weight:600;padding:1px 7px;border-radius:5px;background:var(--subtle);color:var(--dim);border:1px solid var(--line)}
        .badge.green,.ok{color:var(--green);background:rgba(77,204,133,.12);border-color:rgba(77,204,133,.3)}
        .badge.amber,.warn{color:var(--amber);background:rgba(250,184,56,.12);border-color:rgba(250,184,56,.3)}
        .badge.red,.bad{color:var(--red);background:rgba(245,97,97,.12);border-color:rgba(245,97,97,.3)}
        .badge.blue{color:var(--blue);background:rgba(92,133,255,.14);border-color:rgba(92,133,255,.3)}
        .badge.purple{color:var(--purple);background:rgba(179,122,250,.14);border-color:rgba(179,122,250,.3)}
        .bar{height:6px;border-radius:3px;background:\(barBg);overflow:hidden}.bar>i{display:block;height:100%;background:var(--green)}
        table{width:100%;border-collapse:collapse;font-size:12.5px}th{text-align:left;font-weight:600;color:var(--dim);font-size:11px;padding:6px 8px;border-bottom:1px solid var(--line2)}
        td{padding:6px 8px;border-bottom:1px solid var(--line)}tr:last-child td{border-bottom:0}
        .callout{border-left:3px solid var(--accent);background:var(--subtle);padding:8px 12px;border-radius:0 8px 8px 0;margin:10px 0}
        .callout.warn{border-color:var(--amber);background:rgba(250,184,56,.08);color:var(--text)}.callout.bad{border-color:var(--red);background:rgba(245,97,97,.08);color:var(--text)}
        .callout.ok{border-color:var(--green);background:rgba(77,204,133,.08);color:var(--text)}
        svg text{font-family:var(--font)}.cb-chart{width:100%}.cb-legend{display:flex;gap:12px;flex-wrap:wrap;font-size:11px;color:var(--dim);margin-top:6px}
        .cb-legend i{display:inline-block;width:8px;height:8px;border-radius:2px;margin-right:5px}
        .cb-empty{color:var(--faint);font-size:12px;padding:14px 0;text-align:center}
        """
    }

    /// Text colored for the other theme (white text on a light theme, say) is switched to a readable ink. The page
    /// follows the user's theme, light or dark, and mates wrote earlier pages for the dark one. Runs on load and after
    /// the page changes.
    static let readabilityGuard = #"""
    (function(){
      var rgb=function(s){var m=s&&s.match(/rgba?\(([^)]+)\)/);if(!m)return null;var p=m[1].split(/[\s,\/]+/).filter(Boolean).map(parseFloat);return{r:p[0],g:p[1],b:p[2],a:p.length>3?p[3]:1}};
      var lin=function(v){v/=255;return v<=.03928?v/12.92:Math.pow((v+.055)/1.055,2.4)};
      var lum=function(c){return .2126*lin(c.r)+.7152*lin(c.g)+.0722*lin(c.b)};
      var over=function(f,b){return{r:f.r*f.a+b.r*(1-f.a),g:f.g*f.a+b.g*(1-f.a),b:f.b*f.a+b.b*(1-f.a),a:1}};
      var ratio=function(a,b){var x=lum(a),y=lum(b);return(Math.max(x,y)+.05)/(Math.min(x,y)+.05)};
      var page=function(){var c=rgb(getComputedStyle(document.body).backgroundColor);if(c&&c.a>=.5)return c;
        c=rgb(getComputedStyle(document.documentElement).backgroundColor);return c&&c.a>=.5?c:{r:128,g:128,b:128,a:1}};
      var bgOf=function(e,pg){for(;e&&e.nodeType===1&&e!==document.body;e=e.parentElement){var c=rgb(getComputedStyle(e).backgroundColor);if(c&&c.a>=.5)return over(c,pg)}return pg};
      var hasText=function(e){for(var n=e.firstChild;n;n=n.nextSibling)if(n.nodeType===3&&n.nodeValue.trim())return true;return false};
      var fix=function(){if(!document.body)return;var pg=page(),all=document.body.getElementsByTagName('*');
        for(var i=0;i<all.length;i++){var e=all[i];if(e.namespaceURI!=='http://www.w3.org/1999/xhtml'||!hasText(e))continue;
          var fg=rgb(getComputedStyle(e).color);if(!fg)continue;var b=bgOf(e,pg);
          if(ratio(over(fg,b),b)<2.2)e.style.setProperty('color',lum(b)>.4?'rgba(24,24,28,.9)':'rgba(248,248,250,.92)','important')}};
      var queued=false,later=function(){if(queued)return;queued=true;setTimeout(function(){queued=false;fix()},30)};
      document.addEventListener('DOMContentLoaded',function(){fix();new MutationObserver(later).observe(document.body,{childList:true,subtree:true,characterData:true})});
      window.__clawbanFixContrast=fix;
    })();
    """#

    static let runtime = #"""
    (function(){
    var post=function(m){try{window.webkit.messageHandlers.clawban.postMessage(m)}catch(e){}};
    var pending={},seq=0,listeners=[];
    var PAL=['#5C85FF','#4DCC85','#FAB838','#B37AFA','#40C7E0','#F56161','#6B73F2','#E0A458'];
    var esc=function(s){return String(s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]})};
    var num=function(n){n=+n;if(!isFinite(n))return'–';var a=Math.abs(n);if(a>=1e9)return(n/1e9).toFixed(1)+'B';if(a>=1e6)return(n/1e6).toFixed(1)+'M';if(a>=1e4)return(n/1e3).toFixed(1)+'k';return a>=100?String(Math.round(n)):String(+n.toFixed(2))};
    var timeFmt=function(t){var d=new Date(t);return d.getHours()+':'+('0'+d.getMinutes()).slice(-2)};
    var el=function(x){return typeof x==='string'?document.querySelector(x):x};
    var cb=window.clawban={
      board:window.__clawbanBoard||null,
      palette:PAL,
      onBoard:function(fn){listeners.push(fn);if(cb.board)fn(cb.board)},
      query:function(name,opts){return new Promise(function(res,rej){var id=++seq;pending[id]={res:res,rej:rej};post({type:'query',id:id,name:name,range:(opts&&opts.range)||'1h'})})},
      live:function(name,opts,fn){if(typeof opts==='function'){fn=opts;opts={}}opts=opts||{};var every=Math.max(15,opts.every||60)*1000;
        var run=function(){cb.query(name,opts).then(function(r){fn(r,null)},function(e){fn(null,e)})};run();var t=setInterval(function(){if(!document.hidden)run()},every);return function(){clearInterval(t)}},
      open:function(link){post({type:'open',link:String(link)})},
      fmt:{num:num,time:timeFmt},
      esc:esc,
      chart:{},
    };
    window.__clawbanBoard=function(b){cb.board=b;listeners.forEach(function(f){try{f(b)}catch(e){console.error(e)}})};
    window.__clawbanReply=function(id,ok,payload){var p=pending[id];if(!p)return;delete pending[id];ok?p.res(payload):p.rej(new Error(payload))};
    document.addEventListener('click',function(e){var a=e.target.closest&&e.target.closest('a[href]');if(!a)return;var h=a.getAttribute('href');
      if(/^(https?:|clawban:)/.test(h)){e.preventDefault();post({type:'open',link:h})}},true);
    var empty=function(t,msg){t.innerHTML='<div class="cb-empty">'+esc(msg||'No data')+'</div>'};
    var legend=function(names){return'<div class="cb-legend">'+names.map(function(n,i){return'<span><i style="background:'+PAL[i%PAL.length]+'"></i>'+esc(n)+'</span>'}).join('')+'</div>'};
    // chart.line(el, result | {series:[{name,points:[[t,v]]}]}, {area, height})
    cb.chart.line=function(target,data,o){var t=el(target);o=o||{};if(!t)return;var series=data&&data.series;
      if(data&&data.rows&&data.columns){series=data.columns.slice(1).map(function(n,i){return{name:n,points:data.rows.map(function(r){return[r[0],r[i+1]]})}})}
      if(!series||!series.length||!series[0].points.length)return empty(t);
      var W=720,H=o.height||220,L=44,R=22,T=10,B=22,xs=[],mn=Infinity,mx=-Infinity;
      series.forEach(function(s){s.points.forEach(function(p){xs.push(p[0]);if(p[1]!=null){mn=Math.min(mn,p[1]);mx=Math.max(mx,p[1])}})});
      var x0=Math.min.apply(null,xs),x1=Math.max.apply(null,xs);if(o.zero!==false&&mn>0)mn=0;if(mx===mn)mx=mn+1;
      var X=function(x){return L+(x1===x0?0:(x-x0)/(x1-x0))*(W-L-R)},Y=function(v){return T+(1-(v-mn)/(mx-mn))*(H-T-B)};
      var g='';for(var i=0;i<=4;i++){var v=mn+(mx-mn)*i/4,y=Y(v);g+='<line x1="'+L+'" x2="'+(W-R)+'" y1="'+y+'" y2="'+y+'" style="stroke:var(--line)"/><text x="'+(L-6)+'" y="'+(y+3)+'" text-anchor="end" font-size="10" style="fill:var(--dim)">'+num(v)+'</text>'}
      for(var j=0;j<=4;j++){var tx=x0+(x1-x0)*j/4;g+='<text x="'+X(tx)+'" y="'+(H-6)+'" text-anchor="middle" font-size="10" style="fill:var(--dim)">'+timeFmt(tx)+'</text>'}
      series.forEach(function(s,k){var c=PAL[k%PAL.length],d='';s.points.forEach(function(p,i){if(p[1]==null)return;d+=(d&&s.points[i-1]&&s.points[i-1][1]!=null?'L':'M')+X(p[0]).toFixed(1)+' '+Y(p[1]).toFixed(1)});
        if(o.area&&series.length===1)g+='<path d="'+d+' L'+X(x1)+' '+Y(mn)+' L'+X(x0)+' '+Y(mn)+'Z" fill="'+c+'" opacity=".15"/>';
        g+='<path d="'+d+'" fill="none" stroke="'+c+'" stroke-width="1.8" stroke-linejoin="round"/>'});
      t.innerHTML='<svg class="cb-chart" viewBox="0 0 '+W+' '+H+'">'+g+'</svg>'+(series.length>1?legend(series.map(function(s){return s.name})):'')};
    // chart.bar(el, [{label,value,color?}] | {rows:[[label,value]]})
    cb.chart.bar=function(target,items,o){var t=el(target);o=o||{};if(!t)return;
      if(items&&items.rows)items=items.rows.map(function(r){return{label:r[0],value:r[1]}});
      if(!items||!items.length)return empty(t);var mx=Math.max.apply(null,items.map(function(i){return i.value}))||1;
      t.innerHTML=items.map(function(it,i){return'<div style="display:grid;grid-template-columns:minmax(80px,30%) 1fr 56px;gap:10px;align-items:center;margin:5px 0;font-size:12px"><span class="dim" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">'+esc(it.label)+'</span><div class="bar"><i style="width:'+Math.max(1,it.value/mx*100)+'%;background:'+(it.color||PAL[i%PAL.length])+'"></i></div><span class="mono" style="text-align:right">'+num(it.value)+'</span></div>'}).join('')};
    // chart.donut(el, [{label,value,color?}], {center})
    cb.chart.donut=function(target,items,o){var t=el(target);o=o||{};if(!t)return;var tot=(items||[]).reduce(function(a,i){return a+i.value},0);if(!tot)return empty(t);
      var r=52,c=2*Math.PI*r,off=0,g='';items.forEach(function(it,i){var f=it.value/tot*c;g+='<circle cx="70" cy="70" r="'+r+'" fill="none" stroke="'+(it.color||PAL[i%PAL.length])+'" stroke-width="16" stroke-dasharray="'+f+' '+(c-f)+'" stroke-dashoffset="'+(-off)+'" transform="rotate(-90 70 70)"/>';off+=f});
      t.innerHTML='<div class="row" style="gap:18px"><svg width="140" height="140" viewBox="0 0 140 140">'+g+'<text x="70" y="75" text-anchor="middle" font-size="20" font-weight="650" style="fill:var(--text)">'+esc(o.center!=null?o.center:num(tot))+'</text></svg><div>'+items.map(function(it,i){return'<div style="font-size:12px;margin:3px 0"><i style="display:inline-block;width:8px;height:8px;border-radius:2px;margin-right:7px;background:'+(it.color||PAL[i%PAL.length])+'"></i>'+esc(it.label)+' <span class="dim mono">'+num(it.value)+'</span></div>'}).join('')+'</div></div>'};
    // diagram(el, {nodes:[{id,label,status?,detail?}], edges:[[from,to,label?]], direction:'LR'|'TB'})
    var SC={done:'#4DCC85',running:'#5C85FF',review:'#B37AFA',todo:'var(--dim)',blocked:'#F56161',warn:'#FAB838'};
    cb.diagram=function(target,spec){var t=el(target);if(!t)return;var nodes=spec.nodes||[],edges=spec.edges||[],lr=(spec.direction||'LR')!=='TB';
      if(!nodes.length)return empty(t,'Empty diagram');var by={};nodes.forEach(function(n){by[n.id]=n;n._in=[];n._out=[];n._l=0});
      edges.forEach(function(e){if(by[e[0]]&&by[e[1]]){by[e[0]]._out.push(e[1]);by[e[1]]._in.push(e[0])}});
      for(var pass=0;pass<nodes.length;pass++){var ch=false;nodes.forEach(function(n){n._in.forEach(function(p){if(by[p]._l+1>n._l&&by[p]._l<nodes.length){n._l=by[p]._l+1;ch=true}})});if(!ch)break}
      var layers=[];nodes.forEach(function(n){(layers[n._l]=layers[n._l]||[]).push(n)});layers=layers.filter(Boolean);
      var NW=function(n){return Math.max(96,Math.min(220,String(n.label||n.id).length*7+28))},NH=40,GX=lr?(edges.some(function(e){return e[2]})?120:64):28,GY=lr?18:54,pos={},W=0,H=0;
      layers.forEach(function(L,li){var x=0;if(lr){var mw=Math.max.apply(null,L.map(NW));var px=0;for(var k=0;k<li;k++)px+=Math.max.apply(null,layers[k].map(NW))+GX;L.forEach(function(n,i){pos[n.id]={x:px,y:i*(NH+GY),w:mw,h:NH}});W=Math.max(W,px+mw);H=Math.max(H,L.length*(NH+GY)-GY)}
        else{var tw=L.reduce(function(a,n){return a+NW(n)+GX},-GX),cx=0;L.forEach(function(n){pos[n.id]={x:cx,y:li*(NH+GY),w:NW(n),h:NH};cx+=NW(n)+GX});W=Math.max(W,tw);H=Math.max(H,li*(NH+GY)+NH)}});
      var pad=14,g='<defs><marker id="cba" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto"><path d="M0 0L10 5L0 10z" style="fill:var(--dim)"/></marker></defs>';
      edges.forEach(function(e){var a=pos[e[0]],b=pos[e[1]];if(!a||!b)return;var x1,y1,x2,y2,d;
        if(lr){x1=a.x+a.w;y1=a.y+a.h/2;x2=b.x;y2=b.y+b.h/2;var m=(x1+x2)/2;d='M'+x1+' '+y1+' C'+m+' '+y1+' '+m+' '+y2+' '+x2+' '+y2}
        else{x1=a.x+a.w/2;y1=a.y+a.h;x2=b.x+b.w/2;y2=b.y;var m2=(y1+y2)/2;d='M'+x1+' '+y1+' C'+x1+' '+m2+' '+x2+' '+m2+' '+x2+' '+y2}
        g+='<path d="'+d+'" fill="none" style="stroke:var(--line2)" stroke-width="1.4" marker-end="url(#cba)" transform="translate('+pad+' '+pad+')"/>';
        if(e[2])g+='<text x="'+((x1+x2)/2+pad)+'" y="'+((y1+y2)/2+pad-4)+'" text-anchor="middle" font-size="10" style="fill:var(--dim)">'+esc(e[2])+'</text>'});
      nodes.forEach(function(n){var p=pos[n.id],c=SC[n.status]||'var(--faint)',lab=String(n.label||n.id);
        g+='<g transform="translate('+(p.x+pad)+' '+(p.y+pad)+')"><title>'+esc(n.detail||lab)+'</title><rect width="'+p.w+'" height="'+p.h+'" rx="9" style="fill:var(--panel);stroke:'+c+'" stroke-width="1.4"/><circle cx="12" cy="'+p.h/2+'" r="3.5" style="fill:'+c+'"/><text x="24" y="'+(p.h/2+4)+'" font-size="12" style="fill:var(--text)">'+esc(lab.length>30?lab.slice(0,29)+'…':lab)+'</text></g>'});
      t.innerHTML='<svg class="cb-chart" style="max-width:'+(W+pad*2)+'px" viewBox="0 0 '+(W+pad*2)+' '+(H+pad*2)+'">'+g+'</svg>'};
    })();
    """#
}
