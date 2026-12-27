import Foundation

public enum PublicStatusHTML {
    public static let page: String = #"""
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>BetterBlue — Regional API Status</title>
  <style>
    :root {
      --bg: #0b0e14;
      --bg-card: #141a26;
      --bg-elev: #1a2233;
      --border: #242e42;
      --text: #e6edf7;
      --muted: #8b9bb4;
      --dim: #64748b;
      --ok: #34d399;
      --ok-bg: rgba(52, 211, 153, 0.14);
      --warn: #fbbf24;
      --warn-bg: rgba(251, 191, 36, 0.14);
      --bad: #f87171;
      --bad-bg: rgba(248, 113, 113, 0.14);
      --nodata: #94a3b8;
      --nodata-bg: rgba(148, 163, 184, 0.12);
      --beta: #60a5fa;
      --beta-bg: rgba(96, 165, 250, 0.14);
      --radius: 14px;
    }
    @media (prefers-color-scheme: light) {
      :root {
        --bg: #f6f8fb;
        --bg-card: #ffffff;
        --bg-elev: #f1f5f9;
        --border: #e2e8f0;
        --text: #0f172a;
        --muted: #475569;
        --dim: #64748b;
        --ok: #059669;
        --ok-bg: rgba(16, 185, 129, 0.12);
        --warn: #b45309;
        --warn-bg: rgba(245, 158, 11, 0.14);
        --bad: #dc2626;
        --bad-bg: rgba(239, 68, 68, 0.12);
        --nodata: #64748b;
        --nodata-bg: rgba(100, 116, 139, 0.10);
        --beta: #2563eb;
        --beta-bg: rgba(37, 99, 235, 0.10);
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", system-ui, sans-serif;
      font-size: 14px;
      line-height: 1.5;
      -webkit-font-smoothing: antialiased;
    }
    .wrap {
      max-width: 960px;
      margin: 0 auto;
      padding: 28px 20px 56px;
    }
    header {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 16px;
      margin-bottom: 24px;
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 12px;
    }
    .logo {
      width: 40px;
      height: 40px;
      border-radius: 11px;
      background: linear-gradient(135deg, #2563eb, #06b6d4);
      color: #fff;
      font-weight: 700;
      font-size: 16px;
      display: grid;
      place-items: center;
      box-shadow: 0 6px 18px rgba(37, 99, 235, 0.28);
    }
    h1 {
      margin: 0;
      font-size: 20px;
      font-weight: 700;
      letter-spacing: -0.02em;
    }
    .sub {
      color: var(--muted);
      font-size: 13px;
      margin-top: 2px;
    }
    .meta {
      color: var(--dim);
      font-size: 12px;
      text-align: right;
    }
    .toolbar-row {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      margin-bottom: 18px;
    }
    .legend {
      display: flex;
      flex-wrap: wrap;
      gap: 8px;
    }
    .segmented {
      display: inline-flex;
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: 9px;
      padding: 2px;
    }
    .segmented button {
      background: transparent;
      border: none;
      color: var(--muted);
      padding: 5px 12px;
      border-radius: 7px;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
    }
    .segmented button.active {
      background: #2563eb;
      color: #fff;
    }
    .group-row td {
      background: var(--bg-elev);
      font-size: 11px;
      font-weight: 700;
      text-transform: uppercase;
      letter-spacing: 0.06em;
      color: var(--muted);
      padding: 8px 16px;
    }
    .empty-callout {
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 16px 18px;
      margin-bottom: 16px;
      display: none;
    }
    .empty-callout h2 { margin: 0 0 4px; font-size: 15px; }
    .empty-callout p { margin: 0; color: var(--muted); font-size: 13px; }
    .pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      padding: 4px 10px;
      border-radius: 999px;
      font-size: 12px;
      font-weight: 600;
    }
    .dot {
      width: 8px;
      height: 8px;
      border-radius: 50%;
      display: inline-block;
    }
    .pill.healthy { background: var(--ok-bg); color: var(--ok); }
    .pill.healthy .dot { background: var(--ok); }
    .pill.degraded { background: var(--warn-bg); color: var(--warn); }
    .pill.degraded .dot { background: var(--warn); }
    .pill.issues { background: var(--bad-bg); color: var(--bad); }
    .pill.issues .dot { background: var(--bad); }
    .pill.no_data { background: var(--nodata-bg); color: var(--nodata); }
    .pill.no_data .dot { background: var(--nodata); }
    .beta-tag {
      display: inline-block;
      padding: 1px 7px;
      border-radius: 999px;
      font-size: 10px;
      font-weight: 700;
      text-transform: uppercase;
      letter-spacing: 0.04em;
      background: var(--beta-bg);
      color: var(--beta);
      margin-left: 6px;
      vertical-align: middle;
    }
    .card {
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      overflow: hidden;
    }
    table {
      width: 100%;
      border-collapse: collapse;
    }
    th, td {
      padding: 13px 16px;
      text-align: left;
      border-bottom: 1px solid var(--border);
    }
    th {
      font-size: 11px;
      font-weight: 650;
      text-transform: uppercase;
      letter-spacing: 0.05em;
      color: var(--muted);
      background: var(--bg-elev);
    }
    tr:last-child td { border-bottom: none; }
    .region-name {
      font-weight: 650;
      font-size: 14px;
    }
    .activity {
      font-size: 11px;
      color: var(--dim);
      margin-top: 2px;
    }
    .foot {
      margin-top: 20px;
      color: var(--muted);
      font-size: 12px;
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 14px 16px;
    }
    .foot strong { color: var(--text); }
    @media (max-width: 680px) {
      th:nth-child(4), td:nth-child(4),
      th:nth-child(5), td:nth-child(5) { display: none; }
    }
  </style>
</head>
<body>
  <div class="wrap">
    <header>
      <div class="brand">
        <div class="logo">BB</div>
        <div>
          <h1>BetterBlue Regional API Status</h1>
          <div class="sub">Anonymous 7-day community health across automaker backends</div>
        </div>
      </div>
      <div class="meta">
        <div id="updatedLabel">Loading…</div>
        <div id="windowLabel">Rolling 7-day window</div>
      </div>
    </header>

    <div class="toolbar-row">
      <div class="legend">
        <span class="pill healthy"><span class="dot"></span>Working (≥ 85%)</span>
        <span class="pill degraded"><span class="dot"></span>Partial (50–84%)</span>
        <span class="pill issues"><span class="dot"></span>Issues (&lt; 50%)</span>
        <span class="pill no_data"><span class="dot"></span>Not Enough Data</span>
      </div>
      <div class="segmented" id="groupToggle">
        <button data-group="region" class="active">By Region</button>
        <button data-group="brand">By Brand</button>
      </div>
    </div>

    <div id="emptyCallout" class="empty-callout">
      <h2>Gathering Community Reports</h2>
      <p id="emptyCalloutText"></p>
    </div>

    <div class="card">
      <table>
        <thead>
          <tr>
            <th>Brand &amp; Region</th>
            <th>Overall</th>
            <th>Login</th>
            <th>Status</th>
            <th>Commands</th>
          </tr>
        </thead>
        <tbody id="rows">
          <tr><td colspan="5" style="text-align:center;color:var(--muted);padding:32px">Loading regional status…</td></tr>
        </tbody>
      </table>
    </div>

    <div class="foot">
      <strong>Privacy-preserving community diagnostics:</strong> Statuses are computed from opt-in anonymous success/error counts aggregated over a rolling 7-day window. No VINs, accounts, locations, or persistent device IDs are collected. Regions require at least <span id="minReporters">3</span> distinct daily reporters and 10 calls before a health score is published.
    </div>
  </div>

  <script>
    const STATE_LABEL = {
      healthy: 'Working',
      degraded: 'Partial',
      issues: 'Issues',
      no_data: 'No Data'
    };
    const ACTIVITY_LABEL = {
      none: 'Waiting for community reports',
      low: 'Low report volume',
      medium: 'Moderate report volume',
      high: 'High report volume'
    };
    const REGION_FLAG = {
      US: '🇺🇸', CA: '🇨🇦', EU: '🇪🇺', AU: '🇦🇺',
      CN: '🇨🇳', IN: '🇮🇳', JP: '🇯🇵', BR: '🇧🇷', NZ: '🇳🇿'
    };
    function regionWithFlag(code, label) {
      const flag = REGION_FLAG[String(code || '').toUpperCase()] || '';
      return flag ? `${flag} ${label}` : label;
    }

    function pillHTML(state, rate) {
      const label = STATE_LABEL[state] || 'No Data';
      const suffix = (rate !== null && rate !== undefined && state !== 'no_data') ? ` · ${rate}%` : '';
      return `<span class="pill ${state}"><span class="dot"></span>${label}${suffix}</span>`;
    }

    function escapeHTML(s) {
      return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }

    let cachedData = null;
    let groupBy = 'region';

    function renderTable() {
      if (!cachedData) return;
      const data = cachedData;
      const allNoData = data.regions.every(r => r.status === 'no_data');
      const callout = document.getElementById('emptyCallout');
      if (allNoData) {
        callout.style.display = 'block';
        document.getElementById('emptyCalloutText').textContent =
          `Not enough anonymous reports have arrived yet to publish regional scores. Each brand and region requires at least ${data.minReporters} distinct daily reporters and 10 calls over the rolling ${data.windowDays}-day window.`;
      } else {
        callout.style.display = 'none';
      }

      const groups = new Map();
      for (const r of data.regions) {
        const key = groupBy === 'region' ? r.region : r.brand;
        const label = groupBy === 'region' ? regionWithFlag(r.region, r.regionLabel) : r.brandLabel;
        if (!groups.has(key)) groups.set(key, { label, items: [] });
        groups.get(key).items.push(r);
      }

      const tbody = document.getElementById('rows');
      let html = '';
      for (const { label, items } of groups.values()) {
        html += `<tr class="group-row"><td colspan="5">${escapeHTML(label)}</td></tr>`;
        for (const r of items) {
          const name = groupBy === 'region' ? r.brandLabel : regionWithFlag(r.region, r.regionLabel);
          html += `
            <tr>
              <td>
                <div class="region-name">
                  ${escapeHTML(name)}
                  ${r.isBeta ? '<span class="beta-tag">Beta</span>' : ''}
                </div>
                <div class="activity">${escapeHTML(ACTIVITY_LABEL[r.activity] || '')}</div>
              </td>
              <td>${pillHTML(r.status, r.successRate)}</td>
              <td>${pillHTML(r.operations.login.status, r.operations.login.successRate)}</td>
              <td>${pillHTML(r.operations.status.status, r.operations.status.successRate)}</td>
              <td>${pillHTML(r.operations.commands.status, r.operations.commands.successRate)}</td>
            </tr>
          `;
        }
      }
      tbody.innerHTML = html;
    }

    document.getElementById('groupToggle').addEventListener('click', (e) => {
      const btn = e.target.closest('button[data-group]');
      if (!btn) return;
      groupBy = btn.dataset.group;
      for (const b of document.querySelectorAll('#groupToggle button')) {
        b.classList.toggle('active', b === btn);
      }
      renderTable();
    });

    async function load() {
      try {
        const res = await fetch('/v1/telemetry/status', { cache: 'no-store' });
        if (!res.ok) throw new Error('HTTP ' + res.status);
        const data = await res.json();
        cachedData = data;
        document.getElementById('windowLabel').textContent = `Rolling ${data.windowDays}-day window`;
        document.getElementById('minReporters').textContent = data.minReporters;
        const dt = new Date(data.updatedAt * 1000);
        document.getElementById('updatedLabel').textContent = 'Updated ' + dt.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
        renderTable();
      } catch (err) {
        document.getElementById('rows').innerHTML =
          `<tr><td colspan="5" style="text-align:center;color:var(--bad);padding:28px">Unable to load status (${escapeHTML(err.message)})</td></tr>`;
      }
    }
    load();
  </script>
</body>
</html>
"""#
}
