(function () {
  "use strict";

  var SAMPLE_V1 = {
    stackName: "iac-demo-stack",
    stackStatus: "CREATE_COMPLETE",
    projectName: "iac-demo",
    envName: "dev",
    region: "ap-southeast-2",
    templateVersion: "v1",
    updatedAt: "Local Preview · Sample v1",
    outputs: {
      siteBucket: "iac-demo-dev-site-123456789012-ap-southeast-2",
      dataBucket: "iac-demo-dev-123456789012-ap-southeast-2",
      dataBucketArn: "arn:aws:s3:::iac-demo-dev-123456789012-ap-southeast-2",
      tableName: "iac-demo-dev-items",
      tableArn: "arn:aws:dynamodb:ap-southeast-2:123456789012:table/iac-demo-dev-items",
      websiteUrl: "http://iac-demo-dev-site-123456789012-ap-southeast-2.s3-website-ap-southeast-2.amazonaws.com",
      expirationDays: 7,
      ttlAttribute: "none",
      publicSiteEnabled: true
    },
    checks: {
      siteHttpStatus: 200,
      dataBucketPublicStatus: 403,
      dynamoSmokeTest: "PASSED (pk: demo-1)",
      lifecycleStatus: "Enabled (7d)",
      ttlStatus: "DISABLED",
      driftStatus: "IN_SYNC",
      driftedResources: []
    },
    changeSet: []
  };

  var SAMPLE_V2 = {
    stackName: "iac-demo-stack",
    stackStatus: "UPDATE_COMPLETE",
    projectName: "iac-demo",
    envName: "dev",
    region: "ap-southeast-2",
    templateVersion: "v2",
    updatedAt: "Local Preview · Sample v2",
    outputs: {
      siteBucket: "iac-demo-dev-site-123456789012-ap-southeast-2",
      dataBucket: "iac-demo-dev-123456789012-ap-southeast-2",
      dataBucketArn: "arn:aws:s3:::iac-demo-dev-123456789012-ap-southeast-2",
      tableName: "iac-demo-dev-items",
      tableArn: "arn:aws:dynamodb:ap-southeast-2:123456789012:table/iac-demo-dev-items",
      websiteUrl: "http://iac-demo-dev-site-123456789012-ap-southeast-2.s3-website-ap-southeast-2.amazonaws.com",
      expirationDays: 3,
      ttlAttribute: "expires_at",
      publicSiteEnabled: true
    },
    checks: {
      siteHttpStatus: 200,
      dataBucketPublicStatus: 403,
      dynamoSmokeTest: "PASSED (pk: demo-1)",
      lifecycleStatus: "Enabled (3d)",
      ttlStatus: "ENABLED",
      driftStatus: "IN_SYNC",
      driftedResources: []
    },
    changeSet: [
      { logicalId: "DataBucket", resourceType: "AWS::S3::Bucket", action: "Modify", replacement: "False" },
      { logicalId: "ItemsTable", resourceType: "AWS::DynamoDB::Table", action: "Modify", replacement: "False" }
    ]
  };

  var RUNBOOK = [
    { step: 1, title: "Validate", desc: "Check template syntax with AWS CloudFormation + cfn-lint (v1 & v2).", ps: ".\\scripts\\lifecycle.ps1 validate", sh: "scripts/lifecycle.sh validate" },
    { step: 2, title: "Deploy v1", desc: "Provision the stack from params/dev-v1.json and publish this dashboard.", ps: ".\\scripts\\lifecycle.ps1 deploy", sh: "scripts/lifecycle.sh deploy" },
    { step: 3, title: "Verify", desc: "Run S3/DynamoDB smoke tests and HTTP 200/403 checks; refresh config.json.", ps: ".\\scripts\\lifecycle.ps1 verify", sh: "scripts/lifecycle.sh verify" },
    { step: 4, title: "Update v2", desc: "Preview Change Set (expiry 7->3d, TTL on), execute in place, re-verify.", ps: ".\\scripts\\lifecycle.ps1 update", sh: "scripts/lifecycle.sh update" },
    { step: 5, title: "Drift Check", desc: "Detect any out-of-band manual changes made directly in the AWS Console.", ps: ".\\scripts\\lifecycle.ps1 drift", sh: "scripts/lifecycle.sh drift" },
    { step: 6, title: "Teardown", desc: "Empty both S3 buckets, delete the stack, and confirm zero leftover resources.", ps: ".\\scripts\\lifecycle.ps1 teardown", sh: "scripts/lifecycle.sh teardown" }
  ];

  var currentCfg = null;
  var selectedResource = "data";
  var activeShell = "ps";
  var toastTimer = null;

  function $(id) { return document.getElementById(id); }

  function toArray(val) {
    if (!val) return [];
    return Array.isArray(val) ? val : [val];
  }

  function el(tag, attrs, children) {
    var node = document.createElement(tag);
    Object.keys(attrs || {}).forEach(function (k) {
      if (k === "text") node.textContent = attrs[k];
      else node.setAttribute(k, attrs[k]);
    });
    (children || []).forEach(function (c) {
      if (typeof c === "string") node.appendChild(document.createTextNode(c));
      else if (c) node.appendChild(c);
    });
    return node;
  }

  function showToast(msg) {
    var t = $("toast");
    t.textContent = msg;
    t.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.hidden = true; }, 1800);
  }

  function copyText(text, label) {
    function fallback() {
      var ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      try { document.execCommand("copy"); showToast("Copied " + label); }
      catch (_) { showToast("Copy failed"); }
      document.body.removeChild(ta);
    }

    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).then(function () {
        showToast("Copied " + label);
      }).catch(fallback);
    } else {
      fallback();
    }
  }

  // ---- Theme ----
  function applyTheme(theme) {
    document.documentElement.setAttribute("data-theme", theme);
    $("theme-label").textContent = theme === "dark" ? "Light mode" : "Dark mode";
    try { localStorage.setItem("cfn-theme", theme); } catch (_) {}
  }

  function initTheme() {
    var saved = "dark";
    try { saved = localStorage.getItem("cfn-theme") || "dark"; } catch (_) {}
    applyTheme(saved);
    $("theme-toggle").addEventListener("click", function () {
      var next = document.documentElement.getAttribute("data-theme") === "dark" ? "light" : "dark";
      applyTheme(next);
    });
  }

  // ---- Console Deep-Links ----
  function consoleUrls(cfg) {
    var r = encodeURIComponent(cfg.region);
    return {
      stack: "https://" + cfg.region + ".console.aws.amazon.com/cloudformation/home?region=" + r + "#/stacks",
      dataBucket: "https://s3.console.aws.amazon.com/s3/buckets/" + encodeURIComponent(cfg.outputs.dataBucket) + "?region=" + r,
      siteBucket: cfg.outputs.siteBucket
        ? "https://s3.console.aws.amazon.com/s3/buckets/" + encodeURIComponent(cfg.outputs.siteBucket) + "?region=" + r
        : "",
      table: "https://" + cfg.region + ".console.aws.amazon.com/dynamodbv2/home?region=" + r + "#table?name=" + encodeURIComponent(cfg.outputs.tableName)
    };
  }

  // ---- Renderers ----
  function renderHeaderAndKpis(cfg) {
    var o = cfg.outputs;
    var c = cfg.checks || {};
    var ttlOn = o.ttlAttribute && o.ttlAttribute !== "none";
    var resCount = o.publicSiteEnabled ? 4 : 2;
    var urls = consoleUrls(cfg);

    document.title = cfg.stackName + " (" + cfg.templateVersion + ") · CloudFormation Console";
    $("region-pill").textContent = cfg.region;

    var statusPill = $("stack-status-pill");
    statusPill.textContent = cfg.stackStatus || "LIVE";
    statusPill.className = "pill " + (String(cfg.stackStatus).indexOf("COMPLETE") !== -1 ? "pill-success" : "pill-warn");

    $("stack-title").textContent = cfg.stackName;
    $("stack-meta").textContent = "Project: " + cfg.projectName + " · Environment: " + cfg.envName + " · Updated: " + cfg.updatedAt;
    $("console-stack-link").href = urls.stack;

    $("kpi-resources").textContent = String(resCount);
    $("kpi-resources-sub").textContent = o.publicSiteEnabled ? "2 S3 · 1 BucketPolicy · 1 DynamoDB" : "1 S3 DataBucket · 1 DynamoDB";

    var privCode = c.dataBucketPublicStatus;
    $("kpi-security").textContent = privCode === 403 ? "403 Locked" : "AES-256";
    $("kpi-security-sub").textContent = privCode === 403 ? "Public read verified blocked (HTTP 403)" : "SSE-S3 + All Public Access Blocked";

    $("kpi-version").textContent = cfg.templateVersion;
    $("kpi-version-sub").textContent = o.expirationDays + "d Expiry · TTL " + (ttlOn ? "On (" + o.ttlAttribute + ")" : "Off");

    $("svg-data-meta").textContent = (privCode === 403 ? "403 Blocked" : "Private") + " · " + o.expirationDays + "d Expiry";
    $("svg-table-meta").textContent = "PAY_PER_REQUEST · TTL " + (ttlOn ? "On" : "Off");
    $("yaml-version-pill").textContent = cfg.templateVersion;
  }

  function renderVerificationStrip(cfg) {
    var c = cfg.checks || {};
    var drifted = toArray(c.driftedResources);
    var items = [
      {
        label: "Dashboard HTTP",
        value: c.siteHttpStatus ? "HTTP " + c.siteHttpStatus : "Not run",
        state: c.siteHttpStatus === 200 ? "pass" : (c.siteHttpStatus ? "fail" : "idle")
      },
      {
        label: "Private Bucket Probe",
        value: c.dataBucketPublicStatus ? "HTTP " + c.dataBucketPublicStatus + (c.dataBucketPublicStatus === 403 ? " Blocked" : "") : "Not run",
        state: c.dataBucketPublicStatus === 403 ? "pass" : (c.dataBucketPublicStatus ? "fail" : "idle")
      },
      {
        label: "DynamoDB Smoke Test",
        value: c.dynamoSmokeTest || "NOT_RUN",
        state: String(c.dynamoSmokeTest).indexOf("PASSED") === 0 ? "pass" : (c.dynamoSmokeTest === "FAILED" ? "fail" : "idle")
      },
      {
        label: "S3 Lifecycle Cap",
        value: c.lifecycleStatus || ("Enabled (" + cfg.outputs.expirationDays + "d)"),
        state: "pass"
      },
      {
        label: "CloudFormation Drift",
        value: c.driftStatus === "DRIFTED" && drifted.length ? "DRIFTED: " + drifted.join(", ") : (c.driftStatus || "NOT_CHECKED"),
        state: c.driftStatus === "IN_SYNC" ? "pass" : (c.driftStatus === "DRIFTED" ? "warn" : "idle")
      }
    ];

    var strip = $("verify-strip");
    strip.textContent = "";
    items.forEach(function (it) {
      strip.appendChild(el("div", { "class": "check-card" }, [
        el("div", { "class": "check-head" }, [
          el("span", { text: it.label }),
          el("span", { "class": "dot dot-" + it.state, "aria-hidden": "true" })
        ]),
        el("div", { "class": "check-val", text: it.value })
      ]));
    });
  }

  function buildYamlLines(cfg) {
    var o = cfg.outputs;
    var ttlOn = o.ttlAttribute && o.ttlAttribute !== "none";
    var lines = [
      ["Resources:", null, false],
      ["  DataBucket:", "data", false],
      ["    Type: AWS::S3::Bucket", "data", false],
      ["    DeletionPolicy: Delete", "data", false],
      ["    Properties:", "data", false],
      ["      BucketEncryption: AES256", "data", false],
      ["      PublicAccessBlockConfiguration: BlockAll", "data", false],
      ["      LifecycleConfiguration:", "data", false],
      ["        - Id: ExpireObjects", "data", false],
      ["          ExpirationInDays: " + o.expirationDays, "data", o.expirationDays !== 7],
      ["  ItemsTable:", "table", false],
      ["    Type: AWS::DynamoDB::Table", "table", false],
      ["    Properties:", "table", false],
      ["      BillingMode: PAY_PER_REQUEST", "table", false],
      ["      KeySchema: [{ AttributeName: pk, KeyType: HASH }]", "table", false]
    ];
    if (ttlOn) {
      lines.push(["      TimeToLiveSpecification:", "table", true]);
      lines.push(["        AttributeName: " + o.ttlAttribute, "table", true]);
      lines.push(["        Enabled: true", "table", true]);
    }
    lines.push(["  SiteBucket:", "site", false]);
    lines.push(["    Type: AWS::S3::Bucket", "site", false]);
    lines.push(["    Condition: IsPublicSiteEnabled", "site", false]);
    lines.push(["    Properties:", "site", false]);
    lines.push(["      WebsiteConfiguration: { Index: index.html, Error: error.html }", "site", false]);
    lines.push(["  SiteBucketPolicy:", "policy", false]);
    lines.push(["    Type: AWS::S3::BucketPolicy", "policy", false]);
    lines.push(["    Properties:", "policy", false]);
    lines.push(["      Statement: Allow Public s3:GetObject on SiteBucket/*", "policy", false]);
    return lines;
  }

  function describeResource(id, cfg) {
    var o = cfg.outputs;
    var ttlOn = o.ttlAttribute && o.ttlAttribute !== "none";
    var map = {
      data: {
        title: "DataBucket",
        type: "AWS::S3::Bucket",
        body: o.dataBucket + " stores private application data with SSE-S3 AES-256 encryption, all four S3 Public Access blocks active, and automatic object expiration after " + o.expirationDays + " days to stay below the 5 GB cap.",
        tags: ["SSE-S3 AES256", "Public Access Blocked", "Expiry: " + o.expirationDays + "d", "DeletionPolicy: Delete"]
      },
      table: {
        title: "ItemsTable",
        type: "AWS::DynamoDB::Table",
        body: o.tableName + " uses on-demand PAY_PER_REQUEST billing so idle cost stays $0. Partition key is string attribute 'pk'." + (ttlOn ? " DynamoDB TTL is active on '" + o.ttlAttribute + "' to purge expired items automatically." : " DynamoDB TTL is currently off (enabled in v2)."),
        tags: ["PAY_PER_REQUEST", "PK: pk (String)", ttlOn ? "TTL: " + o.ttlAttribute : "TTL: Off", "DeletionPolicy: Delete"]
      },
      site: {
        title: "SiteBucket",
        type: "AWS::S3::Bucket",
        body: (o.siteBucket || "Optional public site bucket") + " serves this static HTML/CSS/JS dashboard over HTTP, separated from DataBucket so lifecycle expiration never deletes site assets.",
        tags: ["Static Website", "Condition: IsPublicSiteEnabled", "Index: index.html", "Error: error.html"]
      },
      policy: {
        title: "SiteBucketPolicy",
        type: "AWS::S3::BucketPolicy",
        body: "Grants read-only s3:GetObject strictly to SiteBucket objects. Public ACLs stay blocked, and DataBucket receives zero public permissions.",
        tags: ["Action: s3:GetObject", "Scoped to SiteBucket/*", "Public ACLs Blocked"]
      }
    };
    return map[id] || map.data;
  }

  function renderArchitecture(cfg) {
    var viewer = $("yaml-viewer");
    viewer.textContent = "";
    buildYamlLines(cfg).forEach(function (row) {
      var cls = "code-line" + (row[2] ? " added" : "");
      var span = el("span", { "class": cls, text: row[0] });
      if (row[1]) span.dataset.res = row[1];
      viewer.appendChild(span);
    });
    selectResource(selectedResource);
  }

  function selectResource(id) {
    selectedResource = id;
    var nodes = document.querySelectorAll("#arch-svg .svg-node");
    Array.prototype.forEach.call(nodes, function (n) {
      n.classList.toggle("active", n.dataset.res === id);
    });

    var lines = document.querySelectorAll("#yaml-viewer .code-line");
    Array.prototype.forEach.call(lines, function (ln) {
      var match = ln.dataset.res === id;
      ln.classList.toggle("hl", match);
      ln.classList.toggle("dim", Boolean(id && !match));
    });

    var info = describeResource(id, currentCfg);
    $("res-detail-title").textContent = info.title;
    $("res-detail-type").textContent = info.type;
    $("res-detail-body").textContent = info.body;
    var tagsEl = $("res-detail-tags");
    tagsEl.textContent = "";
    info.tags.forEach(function (t) {
      tagsEl.appendChild(el("span", { "class": "pill pill-neutral", text: t }));
    });
  }

  function renderDiffAndChangeSet(cfg) {
    var isV2 = cfg.templateVersion !== "v1" || cfg.outputs.expirationDays !== 7 || cfg.outputs.ttlAttribute !== "none";
    $("diff-badge").textContent = isV2 ? "v2 Applied In-Place · Zero Data Loss" : "Ready for v2 In-Place Update";
    $("diff-badge").className = "pill " + (isV2 ? "pill-success" : "pill-info");

    var diffEl = $("diff-lines");
    diffEl.textContent = "";
    [
      ["ctx", "# params/dev-v1.json -> params/dev-v2.json"],
      ["rem", "- ExpirationDays: 7"],
      ["add", "+ ExpirationDays: 3"],
      ["rem", "- EnableTtl: \"false\"  (TimeToLiveSpecification omitted)"],
      ["add", "+ EnableTtl: \"true\"   (TTL enabled on attribute 'expires_at')"],
      ["rem", "- ConfigVersion: \"v1\""],
      ["add", "+ ConfigVersion: \"v2\""]
    ].forEach(function (d) {
      diffEl.appendChild(el("span", { "class": "diff-row diff-" + d[0], text: d[1] }));
    });

    var tbody = $("changeset-body");
    tbody.textContent = "";
    var changes = toArray(cfg.changeSet);
    $("changeset-empty").hidden = changes.length > 0;
    changes.forEach(function (ch) {
      tbody.appendChild(el("tr", {}, [
        el("td", { "class": "mono-val", text: ch.logicalId }),
        el("td", { "class": "mono-val", text: ch.resourceType }),
        el("td", {}, [el("span", { "class": "pill pill-warn", text: ch.action })]),
        el("td", {}, [el("span", { "class": "pill pill-success", text: String(ch.replacement) })])
      ]));
    });
  }

  function renderOutputs(cfg) {
    var o = cfg.outputs;
    var urls = consoleUrls(cfg);
    var rows = [
      { key: "DataBucket", val: o.dataBucket, note: "Private, SSE-S3 AES256, " + o.expirationDays + "d expiry", link: urls.dataBucket },
      { key: "DataBucket ARN", val: o.dataBucketArn, note: "Unique AWS identifier for IAM policies", link: "" },
      { key: "ItemsTable", val: o.tableName, note: "On-demand DynamoDB, TTL: " + (o.ttlAttribute !== "none" ? o.ttlAttribute : "Off"), link: urls.table },
      { key: "ItemsTable ARN", val: o.tableArn, note: "Unique DynamoDB table ARN", link: "" },
      { key: "SiteBucket", val: o.siteBucket || "Disabled", note: "Public static website hosting bucket", link: urls.siteBucket },
      { key: "WebsiteURL", val: o.websiteUrl || "Disabled", note: "HTTP endpoint serving this dashboard", link: o.websiteUrl || "" }
    ];

    var tbody = $("outputs-body");
    tbody.textContent = "";
    rows.forEach(function (r) {
      var actions = el("div", { "class": "action-group" });
      if (r.val && r.val !== "Disabled") {
        var copyBtn = el("button", { type: "button", "class": "btn btn-ghost btn-sm", text: "Copy" });
        copyBtn.addEventListener("click", function () { copyText(r.val, r.key); });
        actions.appendChild(copyBtn);
      }
      if (r.link) {
        actions.appendChild(el("a", {
          href: r.link,
          target: "_blank",
          rel: "noopener noreferrer",
          "class": "btn btn-ghost btn-sm",
          text: "Console ↗"
        }));
      }

      tbody.appendChild(el("tr", {}, [
        el("td", { text: r.key }),
        el("td", { "class": "mono-val", text: r.val }),
        el("td", { text: r.note }),
        el("td", { "class": "col-actions" }, [actions])
      ]));
    });
  }

  function renderRunbook() {
    var list = $("runbook-list");
    list.textContent = "";
    RUNBOOK.forEach(function (item) {
      var cmd = activeShell === "ps" ? item.ps : item.sh;
      var copyBtn = el("button", { type: "button", "class": "btn btn-ghost btn-sm", text: "Copy" });
      copyBtn.addEventListener("click", function () { copyText(cmd, item.title + " command"); });

      list.appendChild(el("li", { "class": "run-card" }, [
        el("div", { "class": "run-head" }, [
          el("span", { "class": "run-title" }, [
            el("span", { "class": "run-num", text: String(item.step) }),
            item.title
          ]),
          copyBtn
        ]),
        el("p", { "class": "run-desc", text: item.desc }),
        el("code", { "class": "run-cmd", text: cmd })
      ]));
    });
  }

  function renderAll(cfg) {
    currentCfg = cfg;
    renderHeaderAndKpis(cfg);
    renderVerificationStrip(cfg);
    renderArchitecture(cfg);
    renderDiffAndChangeSet(cfg);
    renderOutputs(cfg);
  }

  function bindInteractions() {
    var nodes = document.querySelectorAll("#arch-svg .svg-node");
    Array.prototype.forEach.call(nodes, function (node) {
      node.addEventListener("click", function () { selectResource(node.dataset.res); });
      node.addEventListener("keydown", function (e) {
        if (e.key === "Enter" || e.key === " ") {
          e.preventDefault();
          selectResource(node.dataset.res);
        }
      });
    });

    $("tab-ps").addEventListener("click", function () {
      activeShell = "ps";
      $("tab-ps").classList.add("active");
      $("tab-sh").classList.remove("active");
      renderRunbook();
    });
    $("tab-sh").addEventListener("click", function () {
      activeShell = "sh";
      $("tab-sh").classList.add("active");
      $("tab-ps").classList.remove("active");
      renderRunbook();
    });

    $("btn-preview-v1").addEventListener("click", function () {
      $("btn-preview-v1").classList.add("active");
      $("btn-preview-v2").classList.remove("active");
      renderAll(SAMPLE_V1);
    });
    $("btn-preview-v2").addEventListener("click", function () {
      $("btn-preview-v2").classList.add("active");
      $("btn-preview-v1").classList.remove("active");
      renderAll(SAMPLE_V2);
    });
  }

  initTheme();
  bindInteractions();
  renderRunbook();

  fetch("config.json", { cache: "no-store" })
    .then(function (res) {
      if (!res.ok) throw new Error("HTTP " + res.status);
      return res.json();
    })
    .then(function (cfg) {
      $("preview-banner").hidden = true;
      renderAll(cfg);
    })
    .catch(function () {
      $("preview-banner").hidden = false;
      renderAll(SAMPLE_V1);
    });
})();