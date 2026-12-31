const percent = n => n == null ? '—' : n.toFixed(1) + '%';
const rate = n => {
  if (n == null) return '—';
  const i = Math.min(3, Math.max(0, Math.floor(Math.log2(n || 1) / 10)));
  return (n / 1024 ** i).toFixed(i ? 1 : 0) + [' B/s',' KiB/s',' MiB/s',' GiB/s'][i];
};

export function metricRows(card, history, minutes, el) {
  const end = Date.now(), span = minutes * 60000;
  const points = history.filter(p => p.at >= end - span);
  const latest = points.at(-1)?.data;
  const svgNS = 'http://www.w3.org/2000/svg';
  function plot(label, color, read, format, limit = 100) {
    const row = el('div','metric');
    row.style.setProperty('--ink',color);
    const values = points.map(p => p.data ? read(p.data) : null);
    const top = limit || Math.max(1,...values.filter(Number.isFinite));
    const chart = document.createElementNS(svgNS,'svg');
    chart.setAttribute('viewBox','0 0 240 30');
    chart.setAttribute('preserveAspectRatio','none');
    const line = document.createElementNS(svgNS,'path');
    let path = '', previous = 0;
    points.forEach(({at},i) => {
      if (!Number.isFinite(values[i])) { previous = 0; return; }
      const x = 240 * (1 - (end-at) / span);
      const y = 28 - 26 * values[i]/top;
      path += (at-previous > 12000 ? 'M' : 'L') + x.toFixed(2)+' '+y.toFixed(2)+'h0.1';
      previous = at;
    });
    line.setAttribute('d',path);
    chart.append(line);
    const text = el('strong','',latest ? format(read(latest),latest) : '—');
    row.append(el('span','',label),text,chart);
    chart.onpointermove = event => {
      const bounds = chart.getBoundingClientRect();
      const t = end - span + span*(event.clientX-bounds.left)/bounds.width;
      const i = points.findLastIndex(p => p.at <= t+2500);
      text.textContent = i>=0 && Math.abs(points[i].at-t)<6000 && Number.isFinite(values[i])
        ? new Date(points[i].at).toLocaleTimeString()+' · '+format(values[i],points[i].data) : '—';
    };
    chart.onpointerleave = () => { text.textContent = latest ? format(read(latest),latest) : '—'; };
    card.append(row);
  }
  plot('CPU','#24d8bf',d=>d.cpu,percent);
  for (const [index,gpu] of (latest?.gpus || []).entries()) {
    const get = d => d.gpus?.find(g=>g.index===gpu.index) ?? (gpu.index==null ? d.gpus?.[index] : null);
    plot('GPU '+(gpu.index??index),'#bd96ff',d=>get(d)?.usage,percent);
    plot('显存','#ffad58',d=>get(d) ? 100*get(d).used/get(d).total : null,
      (_,d)=>get(d).used+' / '+get(d).total+' MiB');
  }
  if (!latest?.gpus?.length) card.append(el('div','no-gpu','GPU / 显存 · 无可用数据'));
  plot('↓ 下行','#50bafa',d=>d.down,rate,null);
  plot('↑ 上行','#e394c5',d=>d.up,rate,null);
}
