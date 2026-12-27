import Foundation

public enum AdminDashboardHTML {
    public static let page: String = #"""
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>BetterBlue Push Relay — Monitoring</title>
  <style>
    :root {
      --bg: #0b0e14;
      --bg-elev: #121722;
      --bg-card: #161c29;
      --bg-hover: #1d2536;
      --border: #252f42;
      --text: #e6edf7;
      --muted: #8b9bb4;
      --dim: #5d6c85;
      --direct: #38bdf8;
      --selfhosted: #34d399;
      --total: #a78bfa;
      --warn: #fbbf24;
      --danger: #f87171;
      --ok: #34d399;
      --radius: 12px;
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      padding: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", system-ui, sans-serif;
      font-size: 14px;
      line-height: 1.45;
      -webkit-font-smoothing: antialiased;
    }
    .shell {
      max-width: 1280px;
      margin: 0 auto;
      padding: 20px 20px 48px;
    }
    header {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 14px;
      margin-bottom: 20px;
      padding-bottom: 16px;
      border-bottom: 1px solid var(--border);
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 12px;
    }
    .logo {
      width: 36px;
      height: 36px;
      border-radius: 10px;
      background: linear-gradient(135deg, #2563eb, #06b6d4);
      display: grid;
      place-items: center;
      font-weight: 700;
      font-size: 15px;
      color: #fff;
      box-shadow: 0 4px 14px rgba(37, 99, 235, 0.35);
    }
    h1 {
      margin: 0;
      font-size: 18px;
      font-weight: 650;
      letter-spacing: -0.01em;
    }
    .subtitle {
      display: flex;
      align-items: center;
      gap: 8px;
      margin-top: 2px;
      color: var(--muted);
      font-size: 12px;
    }
    .badge {
      display: inline-flex;
      align-items: center;
      gap: 5px;
      padding: 2px 8px;
      border-radius: 999px;
      font-size: 11px;
      font-weight: 600;
      letter-spacing: 0.03em;
      text-transform: uppercase;
      background: rgba(56, 189, 248, 0.14);
      color: var(--direct);
      border: 1px solid rgba(56, 189, 248, 0.28);
    }
    .badge.prod {
      background: rgba(52, 211, 153, 0.14);
      color: var(--selfhosted);
      border-color: rgba(52, 211, 153, 0.3);
    }
    .badge.dev {
      background: rgba(251, 191, 36, 0.14);
      color: var(--warn);
      border-color: rgba(251, 191, 36, 0.3);
    }
    .dot {
      width: 7px;
      height: 7px;
      border-radius: 50%;
      background: var(--ok);
      box-shadow: 0 0 8px var(--ok);
    }
    .dot.off { background: var(--danger); box-shadow: 0 0 8px var(--danger); }
    .controls {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 8px;
    }
    .segmented {
      display: inline-flex;
      background: var(--bg-elev);
      border: 1px solid var(--border);
      border-radius: 9px;
      padding: 2px;
    }
    .segmented button {
      background: transparent;
      border: none;
      color: var(--muted);
      padding: 5px 11px;
      border-radius: 7px;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      transition: background 0.15s, color 0.15s;
    }
    .segmented button.active {
      background: #2563eb;
      color: #fff;
    }
    .btn {
      background: var(--bg-elev);
      border: 1px solid var(--border);
      color: var(--text);
      padding: 6px 12px;
      border-radius: 8px;
      font-size: 12px;
      font-weight: 550;
      cursor: pointer;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      transition: background 0.15s, border-color 0.15s;
    }
    .btn:hover { background: var(--bg-hover); border-color: #35435e; }
    .btn.active { border-color: var(--selfhosted); color: var(--selfhosted); }
    .btn.ghost { color: var(--muted); }

    .kpi-grid {
      display: grid;
      grid-template-columns: repeat(4, minmax(0, 1fr));
      gap: 14px;
      margin-bottom: 16px;
    }
    @media (max-width: 960px) {
      .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
    }
    @media (max-width: 560px) {
      .kpi-grid { grid-template-columns: 1fr; }
    }
    .card {
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 16px 18px;
    }
    .kpi-label {
      color: var(--muted);
      font-size: 12px;
      font-weight: 550;
      display: flex;
      justify-content: space-between;
      align-items: center;
    }
    .kpi-value {
      font-size: 28px;
      font-weight: 700;
      letter-spacing: -0.02em;
      font-variant-numeric: tabular-nums;
      margin: 6px 0 8px;
    }
    .kpi-meta {
      display: flex;
      flex-wrap: wrap;
      gap: 10px;
      font-size: 12px;
      color: var(--muted);
      font-variant-numeric: tabular-nums;
    }
    .pill {
      display: inline-flex;
      align-items: center;
      gap: 5px;
    }
    .swatch {
      width: 8px;
      height: 8px;
      border-radius: 2px;
      display: inline-block;
      flex-shrink: 0;
    }
    .split-bar {
      width: 100%;
      height: 6px;
      border-radius: 999px;
      background: #232c3d;
      overflow: hidden;
      display: flex;
      margin: 8px 0 6px;
    }
    .split-bar > div { height: 100%; transition: width 0.3s ease; }

    .charts-row {
      display: grid;
      grid-template-columns: 2fr 1fr;
      gap: 14px;
      margin-bottom: 16px;
    }
    @media (max-width: 960px) {
      .charts-row { grid-template-columns: 1fr; }
    }
    .chart-card {
      margin-bottom: 16px;
    }
    .charts-row .chart-card { margin-bottom: 0; }
    .card-header {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      margin-bottom: 12px;
    }
    .card-title {
      font-size: 14px;
      font-weight: 650;
      margin: 0;
    }
    .card-sub {
      color: var(--muted);
      font-size: 12px;
      margin-top: 2px;
    }
    .legend {
      display: flex;
      flex-wrap: wrap;
      gap: 8px 14px;
      font-size: 12px;
      color: var(--muted);
    }
    .legend-item {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      cursor: pointer;
      user-select: none;
      transition: opacity 0.15s;
    }
    .legend-item.muted { opacity: 0.32; text-decoration: line-through; }
    .canvas-wrap {
      position: relative;
      width: 100%;
      height: 250px;
    }
    .canvas-wrap.tall { height: 270px; }
    .canvas-wrap canvas {
      width: 100%;
      height: 100%;
      display: block;
    }
    .tooltip {
      position: fixed;
      pointer-events: none;
      z-index: 40;
      background: rgba(15, 20, 30, 0.96);
      border: 1px solid #33415c;
      border-radius: 10px;
      padding: 10px 12px;
      font-size: 12px;
      min-width: 175px;
      box-shadow: 0 12px 32px rgba(0, 0, 0, 0.5);
      display: none;
      font-variant-numeric: tabular-nums;
    }
    .tooltip-title {
      font-weight: 650;
      color: var(--text);
      margin-bottom: 6px;
      padding-bottom: 5px;
      border-bottom: 1px solid var(--border);
    }
    .tooltip-row {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 14px;
      margin: 3px 0;
      color: var(--muted);
    }
    .tooltip-row .val { color: var(--text); font-weight: 600; }

    .donut-layout {
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      gap: 14px;
      height: 250px;
    }
    .donut-wrap {
      position: relative;
      width: 164px;
      height: 164px;
    }
    .donut-wrap canvas { width: 100%; height: 100%; }
    .donut-center {
      position: absolute;
      inset: 0;
      display: flex;
      flex-direction: column;
      align-items: center;
      justify-content: center;
      pointer-events: none;
    }
    .donut-center .big {
      font-size: 22px;
      font-weight: 700;
      font-variant-numeric: tabular-nums;
    }
    .donut-center .small {
      font-size: 11px;
      color: var(--muted);
    }
    .donut-legend {
      width: 100%;
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 10px;
    }
    .donut-stat {
      background: var(--bg-elev);
      border: 1px solid var(--border);
      border-radius: 9px;
      padding: 8px 10px;
    }
    .donut-stat .k { font-size: 11px; color: var(--muted); display: flex; align-items: center; gap: 5px; }
    .donut-stat .v { font-size: 16px; font-weight: 700; margin-top: 2px; font-variant-numeric: tabular-nums; }
    .donut-stat .s { font-size: 11px; color: var(--dim); font-variant-numeric: tabular-nums; }

    table {
      width: 100%;
      border-collapse: collapse;
      font-variant-numeric: tabular-nums;
    }
    th {
      text-align: left;
      color: var(--muted);
      font-size: 11px;
      font-weight: 600;
      text-transform: uppercase;
      letter-spacing: 0.04em;
      padding: 8px 10px;
      border-bottom: 1px solid var(--border);
    }
    th.num, td.num { text-align: right; }
    td {
      padding: 10px;
      border-bottom: 1px solid rgba(37, 47, 66, 0.6);
      font-size: 13px;
    }
    tr:last-child td { border-bottom: none; }
    tr:hover td { background: rgba(255, 255, 255, 0.02); }
    .mode-tag {
      display: inline-block;
      padding: 2px 7px;
      border-radius: 999px;
      font-size: 11px;
      font-weight: 600;
    }
    .mode-tag.direct {
      background: rgba(56, 189, 248, 0.14);
      color: var(--direct);
    }
    .mode-tag.self_hosted {
      background: rgba(52, 211, 153, 0.14);
      color: var(--selfhosted);
    }
    .mini-bar-wrap {
      display: flex;
      align-items: center;
      gap: 8px;
      min-width: 120px;
    }
    .mini-bar {
      flex: 1;
      height: 6px;
      border-radius: 999px;
      background: #232c3d;
      overflow: hidden;
    }
    .mini-bar > div { height: 100%; border-radius: 999px; }
    .empty-state {
      text-align: center;
      color: var(--muted);
      padding: 36px 12px;
      font-size: 13px;
    }

    .auth-overlay {
      position: fixed;
      inset: 0;
      background: rgba(7, 10, 15, 0.85);
      backdrop-filter: blur(8px);
      display: none;
      align-items: center;
      justify-content: center;
      z-index: 50;
      padding: 20px;
    }
    .auth-overlay.open { display: flex; }
    .auth-box {
      width: 100%;
      max-width: 400px;
      background: var(--bg-card);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 24px;
      box-shadow: 0 24px 60px rgba(0, 0, 0, 0.6);
    }
    .auth-box h2 { margin: 0 0 6px; font-size: 17px; }
    .auth-box p { margin: 0 0 16px; color: var(--muted); font-size: 13px; }
    .auth-box input {
      width: 100%;
      background: var(--bg-elev);
      border: 1px solid var(--border);
      border-radius: 9px;
      padding: 10px 12px;
      color: var(--text);
      font-size: 14px;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      margin-bottom: 12px;
      outline: none;
    }
    .auth-box input:focus { border-color: #3b82f6; }
    .auth-box button {
      width: 100%;
      background: #2563eb;
      color: #fff;
      border: none;
      border-radius: 9px;
      padding: 10px 14px;
      font-size: 14px;
      font-weight: 600;
      cursor: pointer;
    }
    .auth-box button:hover { background: #1d4ed8; }
    .auth-error {
      color: var(--danger);
      font-size: 12px;
      margin-bottom: 10px;
      min-height: 16px;
    }
    .banner-error {
      background: rgba(248, 113, 113, 0.12);
      border: 1px solid rgba(248, 113, 113, 0.35);
      color: #fecaca;
      padding: 10px 14px;
      border-radius: 10px;
      margin-bottom: 16px;
      font-size: 13px;
      display: none;
    }
    .footer-note {
      margin-top: 20px;
      color: var(--dim);
      font-size: 12px;
      display: flex;
      justify-content: space-between;
      flex-wrap: wrap;
      gap: 8px;
    }
    .health-filters {
      display: flex;
      flex-wrap: wrap;
      gap: 10px;
      align-items: center;
      margin-bottom: 16px;
    }
    .health-select {
      background: var(--bg-elev);
      border: 1px solid var(--border);
      color: var(--text);
      padding: 6px 10px;
      border-radius: 8px;
      font-size: 12px;
      font-weight: 550;
      outline: none;
    }
    .health-pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      padding: 2px 9px;
      border-radius: 999px;
      font-size: 11px;
      font-weight: 650;
    }
    .health-pill.ok { background: rgba(52, 211, 153, 0.14); color: var(--ok); }
    .health-pill.warn { background: rgba(251, 191, 36, 0.14); color: var(--warn); }
    .health-pill.bad { background: rgba(248, 113, 113, 0.14); color: var(--danger); }
    .err-tag {
      display: inline-block;
      background: rgba(248, 113, 113, 0.12);
      border: 1px solid rgba(248, 113, 113, 0.25);
      color: #fca5a5;
      padding: 1px 7px;
      border-radius: 6px;
      font-size: 11px;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      margin: 2px 4px 2px 0;
    }
    .proto-tag {
      display: inline-block;
      background: rgba(56, 189, 248, 0.10);
      color: var(--direct);
      padding: 1px 6px;
      border-radius: 5px;
      font-size: 10px;
      font-weight: 600;
      margin-right: 4px;
    }
    tr.region-row { cursor: pointer; }
    tr.region-row:hover { background: var(--bg-hover); }
    tr.ops-detail-row td { background: var(--bg-elev); padding: 12px 18px; }
    .ops-mini { width: 100%; border-collapse: collapse; font-size: 12px; }
    .ops-mini th, .ops-mini td { padding: 6px 10px; border-bottom: 1px solid var(--border); }
    .ops-mini tr:last-child td { border-bottom: none; }
    a.btn { text-decoration: none; }
  </style>
</head>
<body>
  <div class="shell">
    <header>
      <div class="brand">
        <div class="logo">BB</div>
        <div>
          <h1>BetterBlue Push Relay</h1>
          <div class="subtitle">
            <span id="envBadge" class="badge">—</span>
            <span><span id="apnsDot" class="dot"></span> <span id="apnsText">APNs</span></span>
            <span>·</span>
            <span id="uptimeText">Uptime —</span>
            <span>·</span>
            <span id="updatedText">Not loaded</span>
          </div>
        </div>
      </div>
      <div class="controls">
        <div class="segmented" id="tabGroup">
          <button data-tab="relay" class="active">Push Relay</button>
          <button data-tab="health">API Health</button>
        </div>
        <div class="segmented" id="rangeGroup">
          <button data-range="24h" class="active">24h</button>
          <button data-range="7d">7d</button>
          <button data-range="30d">30d</button>
          <button data-range="90d">90d</button>
        </div>
        <a href="/status" target="_blank" rel="noopener" class="btn">Public Status ↗</a>
        <button id="autoBtn" class="btn active" title="Auto-refresh every 30 seconds">Auto 30s</button>
        <button id="refreshBtn" class="btn">Refresh</button>
        <button id="signOutBtn" class="btn ghost">Sign Out</button>
      </div>
    </header>

    <div id="bannerError" class="banner-error"></div>

    <div id="relayTab">
    <section class="kpi-grid">
      <div class="card">
        <div class="kpi-label"><span>Unique Clients</span><span id="kpiRange1">24h</span></div>
        <div class="kpi-value" id="kpiUnique">—</div>
        <div class="kpi-meta">
          <span class="pill"><span class="swatch" style="background:var(--direct)"></span>Direct: <strong id="kpiUniqueDirect">—</strong></span>
          <span class="pill"><span class="swatch" style="background:var(--selfhosted)"></span>Self-Hosted: <strong id="kpiUniqueSH">—</strong></span>
        </div>
      </div>

      <div class="card">
        <div class="kpi-label"><span>Total Requests</span><span id="kpiRange2">24h</span></div>
        <div class="kpi-value" id="kpiTotal">—</div>
        <div class="split-bar">
          <div id="splitDirect" style="width:50%;background:var(--direct)"></div>
          <div id="splitSH" style="width:50%;background:var(--selfhosted)"></div>
        </div>
        <div class="kpi-meta">
          <span id="kpiDirectPct">Direct —</span>
          <span id="kpiSHPct">Self-Hosted —</span>
        </div>
      </div>

      <div class="card">
        <div class="kpi-label"><span>Delivery Success</span><span id="kpiRange3">24h</span></div>
        <div class="kpi-value" id="kpiSuccessRate">—</div>
        <div class="kpi-meta">
          <span>Invalid: <strong id="kpiInvalid">—</strong></span>
          <span>429: <strong id="kpiRate">—</strong></span>
          <span>Err: <strong id="kpiErr">—</strong></span>
        </div>
      </div>

      <div class="card">
        <div class="kpi-label"><span>Active Schedules</span><span>Live</span></div>
        <div class="kpi-value" id="kpiWakeups">—</div>
        <div class="kpi-meta">
          <span>Wakeups: <strong id="kpiWakeupsCount">—</strong></span>
          <span>Nightly: <strong id="kpiNightlyCount">—</strong></span>
        </div>
      </div>
    </section>

    <section class="card chart-card">
      <div class="card-header">
        <div>
          <h2 class="card-title">Unique Clients Over Time</h2>
          <div class="card-sub">Distinct anonymized clients per time bucket (salted SHA-256; zero PII stored)</div>
        </div>
        <div class="legend" id="clientsLegend"></div>
      </div>
      <div class="canvas-wrap"><canvas id="clientsChart"></canvas></div>
    </section>

    <section class="charts-row">
      <div class="card chart-card">
        <div class="card-header">
          <div>
            <h2 class="card-title">Direct vs. Self-Hosted Requests</h2>
            <div class="card-sub">App-direct wakeups &amp; nightly vs. BetterBlueServer E2EE &amp; widget relays</div>
          </div>
          <div class="legend">
            <span class="legend-item"><span class="swatch" style="background:var(--direct)"></span>Direct</span>
            <span class="legend-item"><span class="swatch" style="background:var(--selfhosted)"></span>Self-Hosted</span>
          </div>
        </div>
        <div class="canvas-wrap"><canvas id="modeChart"></canvas></div>
      </div>

      <div class="card chart-card">
        <div class="card-header">
          <div>
            <h2 class="card-title">Mode Split</h2>
            <div class="card-sub">Share of requests in selected range</div>
          </div>
        </div>
        <div class="donut-layout">
          <div class="donut-wrap">
            <canvas id="donutChart"></canvas>
            <div class="donut-center">
              <div class="big" id="donutTotal">—</div>
              <div class="small">requests</div>
            </div>
          </div>
          <div class="donut-legend">
            <div class="donut-stat">
              <div class="k"><span class="swatch" style="background:var(--direct)"></span>Direct</div>
              <div class="v" id="donutDirectVal">—</div>
              <div class="s" id="donutDirectSub">—</div>
            </div>
            <div class="donut-stat">
              <div class="k"><span class="swatch" style="background:var(--selfhosted)"></span>Self-Hosted</div>
              <div class="v" id="donutSHVal">—</div>
              <div class="s" id="donutSHSub">—</div>
            </div>
          </div>
        </div>
      </div>
    </section>

    <section class="card chart-card">
      <div class="card-header">
        <div>
          <h2 class="card-title">Requests by Type Over Time</h2>
          <div class="card-sub">Click legend items to filter specific request types</div>
        </div>
        <div class="legend" id="typesLegend"></div>
      </div>
      <div class="canvas-wrap tall"><canvas id="typesChart"></canvas></div>
    </section>

    <section class="card">
      <div class="card-header">
        <div>
          <h2 class="card-title">Request Breakdown &amp; Outcomes</h2>
          <div class="card-sub">Per-endpoint volume and APNs delivery results</div>
        </div>
      </div>
      <div style="overflow-x:auto">
        <table>
          <thead>
            <tr>
              <th>Request Type</th>
              <th>Mode</th>
              <th>Share</th>
              <th class="num">Total</th>
              <th class="num">OK</th>
              <th class="num">Invalid Token</th>
              <th class="num">Rate Limited</th>
              <th class="num">Errors</th>
            </tr>
          </thead>
          <tbody id="breakdownBody">
            <tr><td colspan="8" class="empty-state">Waiting for data…</td></tr>
          </tbody>
        </table>
      </div>
    </section>
    </div>

    <div id="healthTab" style="display:none">
      <div class="health-filters">
        <label style="color:var(--muted);font-size:12px">App Version:</label>
        <select id="healthVersionSelect" class="health-select">
          <option value="all">All Versions</option>
        </select>
        <label style="color:var(--muted);font-size:12px;margin-left:6px">Mode:</label>
        <select id="healthModeSelect" class="health-select">
          <option value="all">All Modes</option>
          <option value="direct">Direct</option>
          <option value="self_hosted">Self-Hosted</option>
        </select>
      </div>

      <section class="kpi-grid">
        <div class="card">
          <div class="kpi-label"><span>Overall Success Rate</span><span id="hkRange1">24h</span></div>
          <div class="kpi-value" id="hkRate">—</div>
          <div class="kpi-meta">
            <span>OK: <strong id="hkOk">—</strong></span>
            <span>Errors: <strong id="hkErr">—</strong></span>
          </div>
        </div>
        <div class="card">
          <div class="kpi-label"><span>Total API Calls</span><span id="hkRange2">24h</span></div>
          <div class="kpi-value" id="hkTotal">—</div>
          <div class="kpi-meta"><span>Aggregated across opt-in apps</span></div>
        </div>
        <div class="card">
          <div class="kpi-label"><span>Daily Reporters</span><span id="hkRange3">24h</span></div>
          <div class="kpi-value" id="hkReporters">—</div>
          <div class="kpi-meta"><span>Unlinkable daily salted hashes</span></div>
        </div>
        <div class="card">
          <div class="kpi-label"><span>Brand × Regions</span><span>Active</span></div>
          <div class="kpi-value" id="hkRegions">—</div>
          <div class="kpi-meta"><span>Click any row to inspect operations</span></div>
        </div>
      </section>

      <section class="card" style="margin-bottom:16px">
        <div class="card-header">
          <div>
            <h2 class="card-title">Brand &amp; Region API Health</h2>
            <div class="card-sub">Click a region row to expand per-operation success rates and top error codes</div>
          </div>
        </div>
        <div style="overflow-x:auto">
          <table>
            <thead>
              <tr>
                <th>Brand &amp; Region</th>
                <th>Health</th>
                <th class="num">Calls</th>
                <th class="num">OK / Err</th>
                <th class="num">Reporters (Affected)</th>
                <th>Top Errors</th>
              </tr>
            </thead>
            <tbody id="healthRegionBody">
              <tr><td colspan="6" class="empty-state">Waiting for diagnostics data…</td></tr>
            </tbody>
          </table>
        </div>
      </section>

      <section class="card">
        <div class="card-header">
          <div>
            <h2 class="card-title">Version Comparison</h2>
            <div class="card-sub">Compare success rate across app versions and builds to catch release regressions</div>
          </div>
        </div>
        <div style="overflow-x:auto">
          <table>
            <thead>
              <tr>
                <th>App Version</th>
                <th>Build</th>
                <th>Success Rate</th>
                <th class="num">Calls</th>
                <th class="num">OK</th>
                <th class="num">Errors</th>
                <th class="num">Reporters</th>
              </tr>
            </thead>
            <tbody id="healthVersionBody">
              <tr><td colspan="7" class="empty-state">Waiting for diagnostics data…</td></tr>
            </tbody>
          </table>
        </div>
      </section>
    </div>

    <div class="footer-note">
      <span>Privacy: Client counts use an installation-local salted SHA-256 hash. No tokens, VINs, or IPs are persisted in telemetry.</span>
      <span id="retentionNote">Retention: 90-day hourly rollups in SQLite</span>
    </div>
  </div>

  <div id="tooltip" class="tooltip"></div>

  <div id="authOverlay" class="auth-overlay">
    <div class="auth-box">
      <h2>Admin Token Required</h2>
      <p>Enter the <code>ADMIN_TOKEN</code> configured on this BetterBlue Push Relay instance.</p>
      <div id="authError" class="auth-error"></div>
      <form id="authForm">
        <input id="tokenInput" type="password" placeholder="Paste ADMIN_TOKEN…" autocomplete="off" required />
        <button type="submit">Unlock Dashboard</button>
      </form>
    </div>
  </div>

  <script>
    const TOKEN_KEY = 'bb_relay_admin_token';
    const TYPE_META = {
      la_push_update:    { label: 'LA Push Update (E2EE)',     color: '#34d399', mode: 'self_hosted' },
      la_push_start:     { label: 'LA Push Start (E2EE)',      color: '#10b981', mode: 'self_hosted' },
      la_push_end:       { label: 'LA Push End (E2EE)',        color: '#059669', mode: 'self_hosted' },
      widget_push_ios:   { label: 'Widget Push (iOS)',         color: '#14b8a6', mode: 'self_hosted' },
      widget_push_watchos:{ label: 'Widget Push (watchOS)',    color: '#2dd4bf', mode: 'self_hosted' },
      wakeup_sent:       { label: 'Wakeup Push Sent',          color: '#38bdf8', mode: 'direct' },
      wakeup_register:   { label: 'Wakeup Register',           color: '#60a5fa', mode: 'direct' },
      wakeup_unregister: { label: 'Wakeup Unregister',         color: '#818cf8', mode: 'direct' },
      nightly_sent:      { label: 'Nightly Push Sent',         color: '#c084fc', mode: 'direct' },
      nightly_register:  { label: 'Nightly Register',          color: '#a78bfa', mode: 'direct' },
      nightly_ack:       { label: 'Nightly Ack',               color: '#e879f9', mode: 'direct' },
      nightly_unregister:{ label: 'Nightly Unregister',        color: '#94a3b8', mode: 'direct' },
      la_start_direct:   { label: 'LA Push-to-Start (Direct)', color: '#fbbf24', mode: 'direct' }
    };

    const state = {
      tab: 'relay',
      range: '24h',
      healthVersion: 'all',
      healthMode: 'all',
      expandedRegions: new Set(),
      autoRefresh: true,
      timer: null,
      data: null,
      healthData: null,
      hiddenClientSeries: new Set(),
      hiddenTypes: new Set(),
      hover: { clients: -1, mode: -1, types: -1 }
    };

    // Support one-time ?token=... bookmark handoff, then immediately scrub from URL
    (function bootstrapTokenFromURL() {
      const params = new URLSearchParams(window.location.search);
      const t = params.get('token');
      if (t) {
        localStorage.setItem(TOKEN_KEY, t.trim());
        params.delete('token');
        const next = params.toString();
        history.replaceState(null, '', window.location.pathname + (next ? '?' + next : ''));
      }
    })();

    const $ = (id) => document.getElementById(id);
    const fmtNum = (n) => (n == null ? '—' : Number(n).toLocaleString());
    const fmtPct = (part, total) => total > 0 ? Math.round((part / total) * 1000) / 10 + '%' : '0%';
    function fmtUptime(sec) {
      if (sec == null) return '—';
      const d = Math.floor(sec / 86400);
      const h = Math.floor((sec % 86400) / 3600);
      const m = Math.floor((sec % 3600) / 60);
      if (d > 0) return `${d}d ${h}h`;
      if (h > 0) return `${h}h ${m}m`;
      return `${m}m`;
    }
    function fmtTick(ts, range) {
      const d = new Date(ts * 1000);
      if (range === '24h') {
        return d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
      }
      if (range === '7d') {
        return d.toLocaleDateString([], { month: 'short', day: 'numeric' }) + ' ' +
               d.toLocaleTimeString([], { hour: 'numeric' });
      }
      return d.toLocaleDateString([], { month: 'short', day: 'numeric' });
    }
    function fmtTooltipTime(ts, bucketSeconds) {
      const d = new Date(ts * 1000);
      if (bucketSeconds >= 86400) {
        return d.toLocaleDateString([], { weekday: 'short', month: 'short', day: 'numeric', year: 'numeric' });
      }
      const end = new Date((ts + bucketSeconds) * 1000);
      return d.toLocaleDateString([], { month: 'short', day: 'numeric' }) + ' · ' +
        d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }) + ' – ' +
        end.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
    }

    function openAuth(msg) {
      $('authError').textContent = msg || '';
      $('authOverlay').classList.add('open');
      setTimeout(() => $('tokenInput').focus(), 50);
    }
    function closeAuth() {
      $('authOverlay').classList.remove('open');
      $('authError').textContent = '';
    }

    async function fetchMetrics() {
      const token = localStorage.getItem(TOKEN_KEY);
      if (!token) {
        openAuth('');
        return;
      }
      $('bannerError').style.display = 'none';
      try {
        const res = await fetch(`/admin/metrics?range=${encodeURIComponent(state.range)}`, {
          headers: { Authorization: `Bearer ${token}` }
        });
        if (res.status === 401) {
          openAuth('Invalid admin token. Please try again.');
          return;
        }
        if (res.status === 404) {
          const err = await res.json().catch(() => ({}));
          $('bannerError').textContent = err.error || 'Admin endpoints disabled on this server (set ADMIN_TOKEN).';
          $('bannerError').style.display = 'block';
          return;
        }
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const data = await res.json();
        closeAuth();
        state.data = data;
        renderAll();
      } catch (err) {
        $('bannerError').textContent = `Failed to load metrics: ${err.message}`;
        $('bannerError').style.display = 'block';
      }
    }

    function renderAll() {
      const d = state.data;
      if (!d) return;

      const envEl = $('envBadge');
      envEl.textContent = d.environment;
      envEl.className = 'badge ' + (d.environment === 'production' ? 'prod' : 'dev');

      $('apnsDot').className = 'dot' + (d.apnsConfigured ? '' : ' off');
      $('apnsText').textContent = d.apnsConfigured ? 'APNs connected' : 'APNs unconfigured';
      $('uptimeText').textContent = 'Uptime ' + fmtUptime(d.uptimeSeconds);
      $('updatedText').textContent = 'Updated ' + new Date(d.generatedAt * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit', second: '2-digit' });

      $('kpiRange1').textContent = d.range;
      $('kpiRange2').textContent = d.range;
      $('kpiRange3').textContent = d.range;

      const s = d.summary;
      $('kpiUnique').textContent = fmtNum(s.uniqueClientsTotal);
      $('kpiUniqueDirect').textContent = fmtNum(s.uniqueClientsDirect);
      $('kpiUniqueSH').textContent = fmtNum(s.uniqueClientsSelfHosted);

      $('kpiTotal').textContent = fmtNum(s.totalRequests);
      const directShare = s.totalRequests > 0 ? (s.directRequests / s.totalRequests) * 100 : 50;
      const shShare = s.totalRequests > 0 ? 100 - directShare : 50;
      $('splitDirect').style.width = (s.totalRequests > 0 ? directShare : 0) + '%';
      $('splitSH').style.width = (s.totalRequests > 0 ? shShare : 0) + '%';
      $('kpiDirectPct').textContent = `Direct ${fmtNum(s.directRequests)} (${fmtPct(s.directRequests, s.totalRequests)})`;
      $('kpiSHPct').textContent = `Self-Hosted ${fmtNum(s.selfHostedRequests)} (${fmtPct(s.selfHostedRequests, s.totalRequests)})`;

      const successRate = s.totalRequests > 0 ? ((s.okCount / s.totalRequests) * 100).toFixed(1) + '%' : '—';
      $('kpiSuccessRate').textContent = successRate;
      $('kpiInvalid').textContent = fmtNum(s.invalidTokenCount);
      $('kpiRate').textContent = fmtNum(s.rateLimitedCount);
      $('kpiErr').textContent = fmtNum(s.errorCount);

      $('kpiWakeups').textContent = fmtNum(d.live.activeWakeups + d.live.nightlyRegistrations);
      $('kpiWakeupsCount').textContent = fmtNum(d.live.activeWakeups);
      $('kpiNightlyCount').textContent = fmtNum(d.live.nightlyRegistrations);

      renderClientsLegend();
      renderTypesLegend();
      if (state.tab === 'relay') {
        drawClientsChart();
        drawModeChart();
        drawDonutChart();
        drawTypesChart();
      }
      renderBreakdownTable();
    }

    function setupCanvas(canvas) {
      const dpr = Math.min(window.devicePixelRatio || 1, 2);
      const rect = canvas.getBoundingClientRect();
      const w = Math.max(10, Math.floor(rect.width));
      const h = Math.max(10, Math.floor(rect.height));
      if (canvas.width !== w * dpr || canvas.height !== h * dpr) {
        canvas.width = w * dpr;
        canvas.height = h * dpr;
      }
      const ctx = canvas.getContext('2d');
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.clearRect(0, 0, w, h);
      return { ctx, w, h };
    }

    function drawAxesAndGrid(ctx, pad, plotW, plotH, maxVal, series, range) {
      const steps = 4;
      const niceMax = Math.max(1, niceCeiling(maxVal));
      ctx.font = '11px -apple-system, BlinkMacSystemFont, system-ui, sans-serif';
      ctx.textBaseline = 'middle';
      for (let i = 0; i <= steps; i++) {
        const y = pad.top + plotH - (plotH * i) / steps;
        const val = Math.round((niceMax * i) / steps);
        ctx.strokeStyle = i === 0 ? '#2b374e' : 'rgba(37, 47, 66, 0.55)';
        ctx.lineWidth = 1;
        ctx.beginPath();
        ctx.moveTo(pad.left, y + 0.5);
        ctx.lineTo(pad.left + plotW, y + 0.5);
        ctx.stroke();

        ctx.fillStyle = '#6f809c';
        ctx.textAlign = 'right';
        ctx.fillText(val >= 1000 ? (val / 1000).toFixed(1) + 'k' : String(val), pad.left - 8, y);
      }

      if (series.length > 0) {
        const labelCount = Math.min(6, series.length);
        ctx.fillStyle = '#6f809c';
        ctx.textAlign = 'center';
        ctx.textBaseline = 'top';
        for (let i = 0; i < labelCount; i++) {
          const idx = labelCount === 1 ? 0 : Math.round((i * (series.length - 1)) / (labelCount - 1));
          const x = pad.left + ((idx + 0.5) / series.length) * plotW;
          ctx.fillText(fmtTick(series[idx].timestamp, range), x, pad.top + plotH + 8);
        }
      }
      return niceMax;
    }

    function niceCeiling(v) {
      if (v <= 4) return Math.max(4, Math.ceil(v));
      const mag = Math.pow(10, Math.floor(Math.log10(v)));
      const norm = v / mag;
      const mult = norm <= 1 ? 1 : norm <= 2 ? 2 : norm <= 5 ? 5 : 10;
      return mult * mag;
    }

    const CLIENT_SERIES = [
      { key: 'uniqueTotal', label: 'Total Unique', color: '#a78bfa' },
      { key: 'uniqueDirect', label: 'Direct', color: '#38bdf8' },
      { key: 'uniqueSelfHosted', label: 'Self-Hosted', color: '#34d399' }
    ];

    function renderClientsLegend() {
      const el = $('clientsLegend');
      el.innerHTML = '';
      for (const s of CLIENT_SERIES) {
        const item = document.createElement('span');
        item.className = 'legend-item' + (state.hiddenClientSeries.has(s.key) ? ' muted' : '');
        item.innerHTML = `<span class="swatch" style="background:${s.color}"></span>${s.label}`;
        item.onclick = () => {
          if (state.hiddenClientSeries.has(s.key)) state.hiddenClientSeries.delete(s.key);
          else state.hiddenClientSeries.add(s.key);
          renderClientsLegend();
          drawClientsChart();
        };
        el.appendChild(item);
      }
    }

    function drawClientsChart() {
      if (!state.data) return;
      const canvas = $('clientsChart');
      const { ctx, w, h } = setupCanvas(canvas);
      const series = state.data.series;
      const pad = { top: 14, right: 14, bottom: 28, left: 42 };
      const plotW = w - pad.left - pad.right;
      const plotH = h - pad.top - pad.bottom;

      const visible = CLIENT_SERIES.filter(s => !state.hiddenClientSeries.has(s.key));
      let maxVal = 0;
      for (const pt of series) {
        for (const s of visible) maxVal = Math.max(maxVal, pt[s.key] || 0);
      }
      const niceMax = drawAxesAndGrid(ctx, pad, plotW, plotH, maxVal, series, state.data.range);

      const xFor = (i) => pad.left + ((i + 0.5) / Math.max(1, series.length)) * plotW;
      const yFor = (v) => pad.top + plotH - (v / niceMax) * plotH;

      // Area + smooth line for each visible series
      for (const s of visible) {
        if (series.length === 0) continue;
        ctx.save();
        ctx.beginPath();
        series.forEach((pt, i) => {
          const x = xFor(i), y = yFor(pt[s.key] || 0);
          if (i === 0) ctx.moveTo(x, y);
          else ctx.lineTo(x, y);
        });
        ctx.strokeStyle = s.color;
        ctx.lineWidth = s.key === 'uniqueTotal' ? 2.5 : 2;
        ctx.lineJoin = 'round';
        ctx.stroke();

        // Subtle gradient fill
        const grad = ctx.createLinearGradient(0, pad.top, 0, pad.top + plotH);
        grad.addColorStop(0, s.color + '28');
        grad.addColorStop(1, s.color + '00');
        ctx.lineTo(xFor(series.length - 1), pad.top + plotH);
        ctx.lineTo(xFor(0), pad.top + plotH);
        ctx.closePath();
        ctx.fillStyle = grad;
        ctx.fill();
        ctx.restore();
      }

      const hi = state.hover.clients;
      if (hi >= 0 && hi < series.length) {
        const hx = xFor(hi);
        ctx.strokeStyle = 'rgba(226, 232, 240, 0.25)';
        ctx.setLineDash([3, 3]);
        ctx.beginPath();
        ctx.moveTo(hx, pad.top);
        ctx.lineTo(hx, pad.top + plotH);
        ctx.stroke();
        ctx.setLineDash([]);

        for (const s of visible) {
          const hy = yFor(series[hi][s.key] || 0);
          ctx.beginPath();
          ctx.arc(hx, hy, 4, 0, Math.PI * 2);
          ctx.fillStyle = s.color;
          ctx.fill();
          ctx.strokeStyle = '#0b0e14';
          ctx.lineWidth = 2;
          ctx.stroke();
        }
      }
    }

    function drawModeChart() {
      if (!state.data) return;
      const canvas = $('modeChart');
      const { ctx, w, h } = setupCanvas(canvas);
      const series = state.data.series;
      const pad = { top: 14, right: 14, bottom: 28, left: 42 };
      const plotW = w - pad.left - pad.right;
      const plotH = h - pad.top - pad.bottom;

      let maxVal = 0;
      for (const pt of series) maxVal = Math.max(maxVal, (pt.directRequests || 0) + (pt.selfHostedRequests || 0));
      const niceMax = drawAxesAndGrid(ctx, pad, plotW, plotH, maxVal, series, state.data.range);

      const n = Math.max(1, series.length);
      const slotW = plotW / n;
      const barW = Math.max(2, Math.min(26, slotW * 0.68));
      const hi = state.hover.mode;

      series.forEach((pt, i) => {
        const cx = pad.left + (i + 0.5) * slotW;
        const x = cx - barW / 2;
        if (hi === i) {
          ctx.fillStyle = 'rgba(255, 255, 255, 0.04)';
          ctx.fillRect(pad.left + i * slotW, pad.top, slotW, plotH);
        }
        const directH = ((pt.directRequests || 0) / niceMax) * plotH;
        const shH = ((pt.selfHostedRequests || 0) / niceMax) * plotH;

        let y = pad.top + plotH;
        if (directH > 0) {
          y -= directH;
          ctx.fillStyle = '#38bdf8';
          ctx.fillRect(x, y, barW, directH);
        }
        if (shH > 0) {
          y -= shH;
          ctx.fillStyle = '#34d399';
          ctx.fillRect(x, y, barW, shH);
        }
      });
    }

    function drawDonutChart() {
      if (!state.data) return;
      const s = state.data.summary;
      const total = s.totalRequests;
      $('donutTotal').textContent = fmtNum(total);
      $('donutDirectVal').textContent = fmtPct(s.directRequests, total);
      $('donutDirectSub').textContent = `${fmtNum(s.directRequests)} req · ${fmtNum(s.uniqueClientsDirect)} clients`;
      $('donutSHVal').textContent = fmtPct(s.selfHostedRequests, total);
      $('donutSHSub').textContent = `${fmtNum(s.selfHostedRequests)} req · ${fmtNum(s.uniqueClientsSelfHosted)} clients`;

      const canvas = $('donutChart');
      const { ctx, w, h } = setupCanvas(canvas);
      const cx = w / 2, cy = h / 2;
      const r = Math.min(w, h) / 2 - 12;
      const lw = 16;

      ctx.lineWidth = lw;
      ctx.lineCap = 'butt';
      if (total <= 0) {
        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.strokeStyle = '#232c3d';
        ctx.stroke();
        return;
      }

      const start = -Math.PI / 2;
      const directAngle = (s.directRequests / total) * Math.PI * 2;
      const shAngle = Math.PI * 2 - directAngle;

      if (s.directRequests > 0) {
        ctx.beginPath();
        ctx.arc(cx, cy, r, start, start + directAngle);
        ctx.strokeStyle = '#38bdf8';
        ctx.stroke();
      }
      if (s.selfHostedRequests > 0) {
        ctx.beginPath();
        ctx.arc(cx, cy, r, start + directAngle, start + directAngle + shAngle);
        ctx.strokeStyle = '#34d399';
        ctx.stroke();
      }
    }

    function activeRequestTypes() {
      if (!state.data) return [];
      const present = new Set(state.data.breakdownByType.map(b => b.requestType));
      const ordered = Object.keys(TYPE_META).filter(k => present.has(k));
      for (const b of state.data.breakdownByType) {
        if (!ordered.includes(b.requestType)) ordered.push(b.requestType);
      }
      return ordered;
    }

    function renderTypesLegend() {
      const el = $('typesLegend');
      el.innerHTML = '';
      const types = activeRequestTypes();
      if (types.length === 0) {
        el.innerHTML = '<span style="color:var(--dim)">No requests in this range yet</span>';
        return;
      }
      for (const t of types) {
        const meta = TYPE_META[t] || { label: t, color: '#94a3b8' };
        const item = document.createElement('span');
        item.className = 'legend-item' + (state.hiddenTypes.has(t) ? ' muted' : '');
        item.innerHTML = `<span class="swatch" style="background:${meta.color}"></span>${meta.label}`;
        item.onclick = () => {
          if (state.hiddenTypes.has(t)) state.hiddenTypes.delete(t);
          else state.hiddenTypes.add(t);
          renderTypesLegend();
          drawTypesChart();
        };
        el.appendChild(item);
      }
    }

    function drawTypesChart() {
      if (!state.data) return;
      const canvas = $('typesChart');
      const { ctx, w, h } = setupCanvas(canvas);
      const series = state.data.series;
      const types = activeRequestTypes().filter(t => !state.hiddenTypes.has(t));
      const pad = { top: 14, right: 14, bottom: 28, left: 42 };
      const plotW = w - pad.left - pad.right;
      const plotH = h - pad.top - pad.bottom;

      let maxVal = 0;
      for (const pt of series) {
        let sum = 0;
        for (const t of types) sum += (pt.byType && pt.byType[t]) || 0;
        maxVal = Math.max(maxVal, sum);
      }
      const niceMax = drawAxesAndGrid(ctx, pad, plotW, plotH, maxVal, series, state.data.range);

      const n = Math.max(1, series.length);
      const slotW = plotW / n;
      const barW = Math.max(2, Math.min(26, slotW * 0.68));
      const hi = state.hover.types;

      series.forEach((pt, i) => {
        const cx = pad.left + (i + 0.5) * slotW;
        const x = cx - barW / 2;
        if (hi === i) {
          ctx.fillStyle = 'rgba(255, 255, 255, 0.04)';
          ctx.fillRect(pad.left + i * slotW, pad.top, slotW, plotH);
        }
        let y = pad.top + plotH;
        for (const t of types) {
          const val = (pt.byType && pt.byType[t]) || 0;
          if (val <= 0) continue;
          const segH = (val / niceMax) * plotH;
          y -= segH;
          ctx.fillStyle = (TYPE_META[t] && TYPE_META[t].color) || '#94a3b8';
          ctx.fillRect(x, y, barW, segH);
        }
      });
    }

    function renderBreakdownTable() {
      const tbody = $('breakdownBody');
      const rows = state.data.breakdownByType;
      const total = state.data.summary.totalRequests;
      if (!rows || rows.length === 0) {
        tbody.innerHTML = '<tr><td colspan="8" class="empty-state">No requests recorded in this range yet. Data populates live as devices and self-hosted servers send pushes.</td></tr>';
        return;
      }
      tbody.innerHTML = rows.map(r => {
        const meta = TYPE_META[r.requestType] || { label: r.label, color: '#94a3b8' };
        const pct = total > 0 ? (r.total / total) * 100 : 0;
        const modeLabel = r.mode === 'self_hosted' ? 'Self-Hosted' : 'Direct';
        return `
          <tr>
            <td><span class="pill"><span class="swatch" style="background:${meta.color}"></span>${r.label}</span></td>
            <td><span class="mode-tag ${r.mode}">${modeLabel}</span></td>
            <td>
              <div class="mini-bar-wrap">
                <div class="mini-bar"><div style="width:${pct.toFixed(1)}%;background:${meta.color}"></div></div>
                <span style="width:42px;text-align:right;color:var(--muted);font-size:12px">${pct.toFixed(1)}%</span>
              </div>
            </td>
            <td class="num"><strong>${fmtNum(r.total)}</strong></td>
            <td class="num" style="color:var(--ok)">${fmtNum(r.ok)}</td>
            <td class="num" style="color:${r.invalidToken > 0 ? 'var(--warn)' : 'var(--dim)'}">${fmtNum(r.invalidToken)}</td>
            <td class="num" style="color:${r.rateLimited > 0 ? 'var(--warn)' : 'var(--dim)'}">${fmtNum(r.rateLimited)}</td>
            <td class="num" style="color:${r.error > 0 ? 'var(--danger)' : 'var(--dim)'}">${fmtNum(r.error)}</td>
          </tr>
        `;
      }).join('');
    }

    // Interactive hover tooltips across all 3 time-series charts
    function attachHover(canvasId, hoverKey, drawFn, buildTooltipRows) {
      const canvas = $(canvasId);
      const tip = $('tooltip');
      canvas.addEventListener('mousemove', (e) => {
        if (!state.data || state.data.series.length === 0) return;
        const rect = canvas.getBoundingClientRect();
        const padLeft = 42, padRight = 14;
        const relX = e.clientX - rect.left - padLeft;
        const plotW = rect.width - padLeft - padRight;
        if (relX < 0 || relX > plotW) {
          if (state.hover[hoverKey] !== -1) {
            state.hover[hoverKey] = -1;
            drawFn();
          }
          tip.style.display = 'none';
          return;
        }
        const idx = Math.min(state.data.series.length - 1, Math.max(0, Math.floor((relX / plotW) * state.data.series.length)));
        if (state.hover[hoverKey] !== idx) {
          state.hover[hoverKey] = idx;
          drawFn();
        }
        const pt = state.data.series[idx];
        const rows = buildTooltipRows(pt);
        tip.innerHTML = `<div class="tooltip-title">${fmtTooltipTime(pt.timestamp, state.data.bucketSeconds)}</div>` +
          rows.map(r => `<div class="tooltip-row"><span>${r.swatch ? `<span class="swatch" style="background:${r.swatch};margin-right:6px"></span>` : ''}${r.label}</span><span class="val">${r.value}</span></div>`).join('');
        tip.style.display = 'block';
        const tipRect = tip.getBoundingClientRect();
        const left = e.clientX + 16 + tipRect.width > window.innerWidth ? e.clientX - tipRect.width - 14 : e.clientX + 16;
        const top = Math.max(8, Math.min(window.innerHeight - tipRect.height - 8, e.clientY - 12));
        tip.style.left = left + 'px';
        tip.style.top = top + 'px';
      });
      canvas.addEventListener('mouseleave', () => {
        if (state.hover[hoverKey] !== -1) {
          state.hover[hoverKey] = -1;
          drawFn();
        }
        tip.style.display = 'none';
      });
    }

    attachHover('clientsChart', 'clients', drawClientsChart, (pt) => [
      { label: 'Total Unique', value: fmtNum(pt.uniqueTotal), swatch: '#a78bfa' },
      { label: 'Direct', value: fmtNum(pt.uniqueDirect), swatch: '#38bdf8' },
      { label: 'Self-Hosted', value: fmtNum(pt.uniqueSelfHosted), swatch: '#34d399' }
    ]);

    attachHover('modeChart', 'mode', drawModeChart, (pt) => {
      const total = (pt.directRequests || 0) + (pt.selfHostedRequests || 0);
      return [
        { label: 'Direct', value: `${fmtNum(pt.directRequests)} (${fmtPct(pt.directRequests, total)})`, swatch: '#38bdf8' },
        { label: 'Self-Hosted', value: `${fmtNum(pt.selfHostedRequests)} (${fmtPct(pt.selfHostedRequests, total)})`, swatch: '#34d399' },
        { label: 'Total', value: fmtNum(total) }
      ];
    });

    attachHover('typesChart', 'types', drawTypesChart, (pt) => {
      const entries = Object.entries(pt.byType || {})
        .filter(([k, v]) => v > 0 && !state.hiddenTypes.has(k))
        .sort((a, b) => b[1] - a[1]);
      if (entries.length === 0) return [{ label: 'No requests', value: '0' }];
      const total = entries.reduce((a, [, v]) => a + v, 0);
      const rows = entries.map(([k, v]) => ({
        label: (TYPE_META[k] && TYPE_META[k].label) || k,
        value: fmtNum(v),
        swatch: (TYPE_META[k] && TYPE_META[k].color) || '#94a3b8'
      }));
      rows.push({ label: 'Total', value: fmtNum(total) });
      return rows;
    });

    function esc(s) {
      return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }
    const REGION_FLAG = {
      US: '🇺🇸', CA: '🇨🇦', EU: '🇪🇺', AU: '🇦🇺',
      CN: '🇨🇳', IN: '🇮🇳', JP: '🇯🇵', BR: '🇧🇷', NZ: '🇳🇿'
    };
    function regionFlagPrefix(code) {
      const f = REGION_FLAG[String(code || '').toUpperCase()] || '';
      return f ? f + ' ' : '';
    }

    function healthPillClass(rate) {
      if (rate >= 0.85) return 'ok';
      if (rate >= 0.50) return 'warn';
      return 'bad';
    }

    async function fetchClientHealth() {
      const token = localStorage.getItem(TOKEN_KEY);
      if (!token) {
        openAuth('');
        return;
      }
      $('bannerError').style.display = 'none';
      const qs = new URLSearchParams({
        range: state.range,
        version: state.healthVersion,
        mode: state.healthMode
      });
      try {
        const res = await fetch(`/admin/client-health?${qs.toString()}`, {
          headers: { Authorization: `Bearer ${token}` }
        });
        if (res.status === 401) {
          openAuth('Invalid admin token. Please try again.');
          return;
        }
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const data = await res.json();
        closeAuth();
        state.healthData = data;
        renderClientHealth();
      } catch (err) {
        $('bannerError').textContent = `Failed to load API health: ${err.message}`;
        $('bannerError').style.display = 'block';
      }
    }

    function renderClientHealth() {
      const h = state.healthData;
      if (!h) return;

      $('hkRange1').textContent = h.range;
      $('hkRange2').textContent = h.range;
      $('hkRange3').textContent = h.range;
      $('hkRate').textContent = h.totalCalls > 0 ? (Math.round(h.overallSuccessRate * 1000) / 10) + '%' : '—';
      $('hkOk').textContent = fmtNum(h.okCalls);
      $('hkErr').textContent = fmtNum(h.errorCalls);
      $('hkTotal').textContent = fmtNum(h.totalCalls);
      $('hkReporters').textContent = fmtNum(h.totalReporters);
      $('hkRegions').textContent = fmtNum(h.regions.length);

      const sel = $('healthVersionSelect');
      const currentVal = state.healthVersion;
      const options = ['all', ...(h.availableVersions || [])];
      sel.innerHTML = options.map(v =>
        `<option value="${esc(v)}"${v === currentVal ? ' selected' : ''}>${v === 'all' ? 'All Versions' : esc(v)}</option>`
      ).join('');

      const rBody = $('healthRegionBody');
      if (!h.regions || h.regions.length === 0) {
        rBody.innerHTML = '<tr><td colspan="6" class="empty-state">No client diagnostics recorded in this range yet.</td></tr>';
      } else {
        rBody.innerHTML = h.regions.map(r => {
          const key = `${r.brand}:${r.region}`;
          const expanded = state.expandedRegions.has(key);
          const pct = Math.round(r.successRate * 1000) / 10;
          const cls = healthPillClass(r.successRate);
          const protos = Object.entries(r.protocols || {})
            .filter(([, c]) => c > 0)
            .map(([k, c]) => `<span class="proto-tag">${esc(k)}: ${fmtNum(c)}</span>`)
            .join('');
          const errs = (r.topErrors || []).map(e =>
            `<span class="err-tag">${esc(e.errorType)}${e.errorCode != null ? ' (' + e.errorCode + ')' : ''} ×${fmtNum(e.count)}</span>`
          ).join('') || '<span style="color:var(--dim)">None</span>';

          let detailRow = '';
          if (expanded) {
            const opRows = (r.operations || []).map(o => {
              const oPct = Math.round(o.successRate * 1000) / 10;
              const oCls = healthPillClass(o.successRate);
              const oErrs = (o.topErrors || []).map(e =>
                `<span class="err-tag">${esc(e.errorType)}${e.errorCode != null ? ' (' + e.errorCode + ')' : ''} ×${fmtNum(e.count)}</span>`
              ).join('') || '<span style="color:var(--dim)">—</span>';
              return `<tr>
                <td><strong>${esc(o.label)}</strong> <span style="color:var(--dim)">(${esc(o.operation)})</span></td>
                <td><span class="health-pill ${oCls}">${oPct}%</span></td>
                <td class="num">${fmtNum(o.total)}</td>
                <td class="num">${fmtNum(o.ok)} / ${fmtNum(o.error)}</td>
                <td class="num">${fmtNum(o.affectedReporters)}</td>
                <td>${oErrs}</td>
              </tr>`;
            }).join('');
            detailRow = `<tr class="ops-detail-row"><td colspan="6">
              <table class="ops-mini">
                <thead><tr><th>Operation</th><th>Success</th><th class="num">Calls</th><th class="num">OK / Err</th><th class="num">Affected Reporters</th><th>Top Errors</th></tr></thead>
                <tbody>${opRows}</tbody>
              </table>
            </td></tr>`;
          }

          return `<tr class="region-row" data-rkey="${esc(key)}">
            <td><strong>${expanded ? '▾ ' : '▸ '}${regionFlagPrefix(r.region)}${esc(r.brandLabel)} ${esc(r.regionLabel)}</strong><div>${protos}</div></td>
            <td><span class="health-pill ${cls}">${pct}%</span></td>
            <td class="num">${fmtNum(r.total)}</td>
            <td class="num">${fmtNum(r.ok)} / ${fmtNum(r.error)}</td>
            <td class="num">${fmtNum(r.totalReporters)} (${fmtNum(r.affectedReporters)})</td>
            <td>${errs}</td>
          </tr>${detailRow}`;
        }).join('');
      }

      const vBody = $('healthVersionBody');
      if (!h.versions || h.versions.length === 0) {
        vBody.innerHTML = '<tr><td colspan="7" class="empty-state">No version data in this range.</td></tr>';
      } else {
        vBody.innerHTML = h.versions.map(v => {
          const pct = Math.round(v.successRate * 1000) / 10;
          const cls = healthPillClass(v.successRate);
          return `<tr>
            <td><strong>${esc(v.appVersion)}</strong></td>
            <td><code>${esc(v.buildNumber)}</code></td>
            <td><span class="health-pill ${cls}">${pct}%</span></td>
            <td class="num">${fmtNum(v.total)}</td>
            <td class="num">${fmtNum(v.ok)}</td>
            <td class="num">${fmtNum(v.error)}</td>
            <td class="num">${fmtNum(v.reporters)}</td>
          </tr>`;
        }).join('');
      }
    }

    function fetchActiveTab() {
      if (state.tab === 'health') {
        fetchClientHealth();
      } else {
        fetchMetrics();
      }
    }

    // Event bindings
    $('tabGroup').addEventListener('click', (e) => {
      const btn = e.target.closest('button[data-tab]');
      if (!btn) return;
      state.tab = btn.dataset.tab;
      for (const b of $('tabGroup').querySelectorAll('button')) {
        b.classList.toggle('active', b === btn);
      }
      $('relayTab').style.display = state.tab === 'relay' ? '' : 'none';
      $('healthTab').style.display = state.tab === 'health' ? '' : 'none';
      fetchActiveTab();
    });

    $('healthVersionSelect').addEventListener('change', (e) => {
      state.healthVersion = e.target.value;
      fetchClientHealth();
    });

    $('healthModeSelect').addEventListener('change', (e) => {
      state.healthMode = e.target.value;
      fetchClientHealth();
    });

    $('healthRegionBody').addEventListener('click', (e) => {
      const row = e.target.closest('tr.region-row');
      if (!row) return;
      const key = row.dataset.rkey;
      if (state.expandedRegions.has(key)) state.expandedRegions.delete(key);
      else state.expandedRegions.add(key);
      renderClientHealth();
    });

    $('rangeGroup').addEventListener('click', (e) => {
      const btn = e.target.closest('button[data-range]');
      if (!btn) return;
      state.range = btn.dataset.range;
      for (const b of $('rangeGroup').querySelectorAll('button')) {
        b.classList.toggle('active', b === btn);
      }
      fetchActiveTab();
    });

    $('refreshBtn').addEventListener('click', fetchActiveTab);

    function resetTimer() {
      if (state.timer) clearInterval(state.timer);
      if (state.autoRefresh) state.timer = setInterval(fetchActiveTab, 30000);
    }
    $('autoBtn').addEventListener('click', () => {
      state.autoRefresh = !state.autoRefresh;
      $('autoBtn').classList.toggle('active', state.autoRefresh);
      $('autoBtn').textContent = state.autoRefresh ? 'Auto 30s' : 'Auto Off';
      resetTimer();
    });

    $('signOutBtn').addEventListener('click', () => {
      localStorage.removeItem(TOKEN_KEY);
      openAuth('Signed out.');
    });

    $('authForm').addEventListener('submit', (e) => {
      e.preventDefault();
      const val = $('tokenInput').value.trim();
      if (!val) return;
      localStorage.setItem(TOKEN_KEY, val);
      $('tokenInput').value = '';
      fetchActiveTab();
    });

    window.addEventListener('resize', () => {
      if (!state.data || state.tab !== 'relay') return;
      drawClientsChart();
      drawModeChart();
      drawDonutChart();
      drawTypesChart();
    });

    resetTimer();
    fetchMetrics();
  </script>
</body>
</html>
"""#
}
