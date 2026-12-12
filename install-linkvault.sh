#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "Please run as root: bash install-linkvault.sh"
  exit 1
fi

echo "[1/5] Installing Debian packages..."
apt-get update -qq
apt-get install -y -qq python3-flask python3-gunicorn gunicorn python3-yaml lighttpd sqlite3

echo "[2/5] Creating directories..."
mkdir -p /var/www/html/vault/templates /var/www/html/vault/static /var/lib/linkvault/uploads

echo "[3/5] Writing application files..."
cat << 'EOF' > /var/www/html/vault/app.py
import os, re, json, uuid, sqlite3, urllib.request
from datetime import datetime, timezone
from flask import Flask, request, jsonify, render_template, send_from_directory, Blueprint
import yaml

DATA_DIR = "/var/lib/linkvault"
DB_PATH = os.path.join(DATA_DIR, "linkvault.db")
UPLOAD_DIR = os.path.join(DATA_DIR, "uploads")
ALLOWED_EXT = {"png", "jpg", "jpeg", "gif", "webp"}

os.makedirs(DATA_DIR, exist_ok=True)
os.makedirs(UPLOAD_DIR, exist_ok=True)

app = Flask(__name__, static_url_path="/vault/static", static_folder="static", template_folder="templates")
app.config["MAX_CONTENT_LENGTH"] = 16 * 1024 * 1024
bp = Blueprint("vault", __name__, url_prefix="/vault")

def get_db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON")
    return conn

def init_db():
    with get_db() as conn:
        conn.executescript("""
            CREATE TABLE IF NOT EXISTS profiles (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE NOT NULL, created_at TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS categories (id INTEGER PRIMARY KEY AUTOINCREMENT, profile_id INTEGER NOT NULL, name TEXT NOT NULL, color TEXT DEFAULT '#60a5fa', icon TEXT DEFAULT 'folder', FOREIGN KEY (profile_id) REFERENCES profiles(id) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS links (id INTEGER PRIMARY KEY AUTOINCREMENT, profile_id INTEGER NOT NULL, category_id INTEGER, title TEXT NOT NULL, url TEXT NOT NULL, description TEXT DEFAULT '', observation TEXT DEFAULT '', price REAL, currency TEXT DEFAULT 'CZK', contact_name TEXT DEFAULT '', contact_phone TEXT DEFAULT '', contact_email TEXT DEFAULT '', due_date TEXT DEFAULT '', tags TEXT DEFAULT '', is_favorite INTEGER DEFAULT 0, is_deleted INTEGER DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, FOREIGN KEY (profile_id) REFERENCES profiles(id) ON DELETE CASCADE, FOREIGN KEY (category_id) REFERENCES categories(id) ON DELETE SET NULL);
            CREATE TABLE IF NOT EXISTS price_history (id INTEGER PRIMARY KEY AUTOINCREMENT, link_id INTEGER NOT NULL, price REAL NOT NULL, currency TEXT NOT NULL, recorded_at TEXT NOT NULL, FOREIGN KEY (link_id) REFERENCES links(id) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS screenshots (id INTEGER PRIMARY KEY AUTOINCREMENT, link_id INTEGER NOT NULL, filename TEXT NOT NULL, uploaded_at TEXT NOT NULL, FOREIGN KEY (link_id) REFERENCES links(id) ON DELETE CASCADE);
        """)
        if conn.execute("SELECT COUNT(*) as c FROM profiles").fetchone()["c"] == 0:
            conn.execute("INSERT INTO profiles (name, created_at) VALUES (?, ?)", ("Default", datetime.now(timezone.utc).isoformat()))

init_db()
now_iso = lambda: datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
allowed_file = lambda f: "." in f and f.rsplit(".", 1)[1].lower() in ALLOWED_EXT

def fetch_meta(url):
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 LinkVault/2.0"})
        with urllib.request.urlopen(req, timeout=4) as resp:
            html = resp.read(65536).decode("utf-8", errors="ignore")
            t = re.search(r"<title[^>]*>(.*?)</title>", html, re.IGNORECASE | re.DOTALL)
            d = re.search(r'<meta[^>]+name=["\']description["\'][^>]+content=["\'](.*?)["\']', html, re.IGNORECASE)
            return (re.sub(r"\s+", " ", t.group(1)).strip() if t else ""), (re.sub(r"\s+", " ", d.group(1)).strip() if d else "")
    except Exception:
        return "", ""

@bp.route("/")
def index(): return render_template("index.html")

@bp.route("/uploads/<path:filename>")
def serve_upload(filename): return send_from_directory(UPLOAD_DIR, filename)

@bp.route("/api/profiles", methods=["GET", "POST"])
def handle_profiles():
    with get_db() as conn:
        if request.method == "GET": return jsonify([dict(r) for r in conn.execute("SELECT * FROM profiles ORDER BY id ASC").fetchall()])
        name = ((request.json or {}).get("name") or "").strip()
        if not name: return jsonify({"error": "Profile name required"}), 400
        try:
            cur = conn.execute("INSERT INTO profiles (name, created_at) VALUES (?, ?)", (name, now_iso()))
            return jsonify({"id": cur.lastrowid, "name": name}), 201
        except sqlite3.IntegrityError: return jsonify({"error": "Profile already exists"}), 400

@bp.route("/api/profiles/<int:pid>", methods=["DELETE"])
def delete_profile(pid):
    with get_db() as conn:
        if conn.execute("SELECT COUNT(*) as c FROM profiles").fetchone()["c"] <= 1: return jsonify({"error": "Cannot delete last profile"}), 400
        conn.execute("DELETE FROM profiles WHERE id = ?", (pid,))
        return jsonify({"status": "deleted"})
@bp.route("/api/categories", methods=["GET", "POST"])
def handle_categories():
    pid = request.args.get("profile_id", 1, type=int)
    with get_db() as conn:
        if request.method == "GET":
            rows = conn.execute("SELECT c.*, COUNT(l.id) as link_count FROM categories c LEFT JOIN links l ON c.id = l.category_id AND l.is_deleted = 0 WHERE c.profile_id = ? GROUP BY c.id ORDER BY c.name ASC", (pid,)).fetchall()
            return jsonify([dict(r) for r in rows])
        d = request.json or {}
        name = (d.get("name") or "").strip()
        if not name: return jsonify({"error": "Category name required"}), 400
        cur = conn.execute("INSERT INTO categories (profile_id, name, color, icon) VALUES (?, ?, ?, ?)", (d.get("profile_id", 1), name, d.get("color", "#60a5fa"), d.get("icon", "folder")))
        return jsonify({"id": cur.lastrowid, "name": name}), 201

@bp.route("/api/categories/<int:cid>", methods=["PUT", "DELETE"])
def modify_category(cid):
    with get_db() as conn:
        if request.method == "DELETE":
            conn.execute("DELETE FROM categories WHERE id = ?", (cid,))
            return jsonify({"status": "deleted"})
        d = request.json or {}
        conn.execute("UPDATE categories SET name = ?, color = ?, icon = ? WHERE id = ?", (d.get("name"), d.get("color", "#60a5fa"), d.get("icon", "folder"), cid))
        return jsonify({"status": "updated"})

@bp.route("/api/fetch-meta", methods=["POST"])
def api_fetch_meta():
    url = ((request.json or {}).get("url") or "").strip()
    if not url: return jsonify({"title": "", "description": ""})
    if not url.startswith(("http://", "https://")): url = "https://" + url
    t, d = fetch_meta(url)
    return jsonify({"title": t, "description": d})

@bp.route("/api/links", methods=["GET", "POST"])
def handle_links():
    with get_db() as conn:
        if request.method == "GET":
            pid, trash = request.args.get("profile_id", 1, type=int), request.args.get("trash", 0, type=int)
            links = conn.execute("SELECT l.*, c.name as category_name, c.color as category_color FROM links l LEFT JOIN categories c ON l.category_id = c.id WHERE l.profile_id = ? AND l.is_deleted = ? ORDER BY l.is_favorite DESC, l.created_at DESC", (pid, trash)).fetchall()
            res = []
            for r in links:
                item = dict(r)
                item["screenshots"] = [dict(s) for s in conn.execute("SELECT id, filename FROM screenshots WHERE link_id = ?", (r["id"],)).fetchall()]
                item["price_history"] = [dict(p) for p in conn.execute("SELECT price, currency, recorded_at FROM price_history WHERE link_id = ? ORDER BY recorded_at DESC", (r["id"],)).fetchall()]
                res.append(item)
            return jsonify(res)
        d = request.json or {}
        url = (d.get("url") or "").strip()
        if not url: return jsonify({"error": "URL required"}), 400
        if not url.startswith(("http://", "https://")): url = "https://" + url
        title = (d.get("title") or "").strip() or url
        ts = now_iso()
        p_val = float(d["price"]) if d.get("price") not in (None, "") else None
        curr = d.get("currency", "CZK")
        cur = conn.execute("INSERT INTO links (profile_id, category_id, title, url, description, observation, price, currency, contact_name, contact_phone, contact_email, due_date, tags, is_favorite, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (d.get("profile_id", 1), d.get("category_id") or None, title, url, d.get("description", ""), d.get("observation", ""), p_val, curr, d.get("contact_name", ""), d.get("contact_phone", ""), d.get("contact_email", ""), d.get("due_date", ""), d.get("tags", ""), 1 if d.get("is_favorite") else 0, ts, ts))
        lid = cur.lastrowid
        if p_val is not None: conn.execute("INSERT INTO price_history (link_id, price, currency, recorded_at) VALUES (?, ?, ?, ?)", (lid, p_val, curr, ts))
        return jsonify({"id": lid}), 201

@bp.route("/api/links/<int:lid>", methods=["PUT", "DELETE"])
def modify_link(lid):
    with get_db() as conn:
        if request.method == "DELETE":
            if request.args.get("permanent", 0, type=int):
                for s in conn.execute("SELECT filename FROM screenshots WHERE link_id = ?", (lid,)).fetchall():
                    fp = os.path.join(UPLOAD_DIR, s["filename"])
                    if os.path.exists(fp): os.remove(fp)
                conn.execute("DELETE FROM links WHERE id = ?", (lid,))
            else: conn.execute("UPDATE links SET is_deleted = 1, updated_at = ? WHERE id = ?", (now_iso(), lid))
            return jsonify({"status": "deleted"})
        d = request.json or {}
        if d.get("restore"):
            conn.execute("UPDATE links SET is_deleted = 0, updated_at = ? WHERE id = ?", (now_iso(), lid))
            return jsonify({"status": "restored"})
        if "toggle_favorite" in d:
            conn.execute("UPDATE links SET is_favorite = ?, updated_at = ? WHERE id = ?", (1 if d["toggle_favorite"] else 0, now_iso(), lid))
            return jsonify({"status": "updated"})
        old = conn.execute("SELECT price, currency FROM links WHERE id = ?", (lid,)).fetchone()
        p_val = float(d["price"]) if d.get("price") not in (None, "") else None
        curr, ts = d.get("currency", "CZK"), now_iso()
        conn.execute("UPDATE links SET category_id=?, title=?, url=?, description=?, observation=?, price=?, currency=?, contact_name=?, contact_phone=?, contact_email=?, due_date=?, tags=?, is_favorite=?, updated_at=? WHERE id=?",
            (d.get("category_id") or None, d.get("title"), d.get("url"), d.get("description", ""), d.get("observation", ""), p_val, curr, d.get("contact_name", ""), d.get("contact_phone", ""), d.get("contact_email", ""), d.get("due_date", ""), d.get("tags", ""), 1 if d.get("is_favorite") else 0, ts, lid))
        if p_val is not None and (not old or old["price"] != p_val or old["currency"] != curr):
            conn.execute("INSERT INTO price_history (link_id, price, currency, recorded_at) VALUES (?, ?, ?, ?)", (lid, p_val, curr, ts))
        return jsonify({"status": "updated"})

@bp.route("/api/links/<int:lid>/screenshots", methods=["POST"])
def upload_screenshots(lid):
    saved = []
    with get_db() as conn:
        for f in request.files.getlist("screenshots"):
            if f and allowed_file(f.filename):
                fname = f"{lid}_{uuid.uuid4().hex[:10]}.{f.filename.rsplit('.', 1)[1].lower()}"
                f.save(os.path.join(UPLOAD_DIR, fname))
                cur = conn.execute("INSERT INTO screenshots (link_id, filename, uploaded_at) VALUES (?, ?, ?)", (lid, fname, now_iso()))
                saved.append({"id": cur.lastrowid, "filename": fname})
    return jsonify(saved), 201

@bp.route("/api/screenshots/<int:sid>", methods=["DELETE"])
def delete_screenshot(sid):
    with get_db() as conn:
        row = conn.execute("SELECT filename FROM screenshots WHERE id = ?", (sid,)).fetchone()
        if row:
            fp = os.path.join(UPLOAD_DIR, row["filename"])
            if os.path.exists(fp): os.remove(fp)
            conn.execute("DELETE FROM screenshots WHERE id = ?", (sid,))
    return jsonify({"status": "deleted"})

@bp.route("/api/export/<fmt>", methods=["GET"])
def export_data(fmt):
    pid = request.args.get("profile_id", 1, type=int)
    with get_db() as conn:
        cats = [dict(r) for r in conn.execute("SELECT * FROM categories WHERE profile_id = ?", (pid,)).fetchall()]
        links = [dict(r) for r in conn.execute("SELECT * FROM links WHERE profile_id = ? AND is_deleted = 0", (pid,)).fetchall()]
    payload = {"exported_at": now_iso(), "categories": cats, "links": links}
    if fmt == "yaml": return app.response_class(yaml.safe_dump(payload, allow_unicode=True, sort_keys=False), mimetype="text/yaml")
    return jsonify(payload)

@bp.route("/api/import", methods=["POST"])
def import_data():
    pid = request.form.get("profile_id", 1, type=int)
    file = request.files.get("file")
    if not file: return jsonify({"error": "No file"}), 400
    raw = file.read().decode("utf-8", errors="ignore")
    data = yaml.safe_load(raw) if file.filename.endswith((".yml", ".yaml")) else json.loads(raw)
    ts, imported, cat_map = now_iso(), 0, {}
    with get_db() as conn:
        for c in data.get("categories", []):
            cur = conn.execute("INSERT INTO categories (profile_id, name, color, icon) VALUES (?, ?, ?, ?)", (pid, c.get("name", "Imported"), c.get("color", "#60a5fa"), c.get("icon", "folder")))
            cat_map[c.get("id")] = cur.lastrowid
        for l in data.get("links", []):
            conn.execute("INSERT INTO links (profile_id, category_id, title, url, description, observation, price, currency, contact_name, contact_phone, contact_email, due_date, tags, is_favorite, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, cat_map.get(l.get("category_id")), l.get("title", l.get("url")), l.get("url"), l.get("description", ""), l.get("observation", ""), l.get("price"), l.get("currency", "CZK"), l.get("contact_name", ""), l.get("contact_phone", ""), l.get("contact_email", ""), l.get("due_date", ""), l.get("tags", ""), 1 if l.get("is_favorite") else 0, ts, ts))
            imported += 1
    return jsonify({"imported": imported})

app.register_blueprint(bp)
if __name__ == "__main__": app.run(host="127.0.0.1", port=8080)
EOF

cat << 'EOF' > /var/www/html/vault/templates/index.html
<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>LinkVault</title>
  <link rel="stylesheet" href="/vault/static/style.css">
</head>
<body>
  <div id="drawerBackdrop" class="drawer-backdrop"></div>
  <div class="app-shell">
    <aside id="sidebar" class="sidebar">
      <div class="brand">
        <div class="brand-logo">LV</div>
        <span class="brand-name">LinkVault</span>
        <button id="closeDrawerBtn" class="icon-btn mobile-only" aria-label="Close menu">✕</button>
      </div>
      <div class="profile-box">
        <label for="profileSelect">Profile</label>
        <div class="profile-controls">
          <select id="profileSelect"></select>
          <button id="addProfileBtn" class="icon-btn accent-blue" title="New Profile">+</button>
          <button id="delProfileBtn" class="icon-btn accent-red" title="Delete Profile">🗑</button>
        </div>
      </div>
      <nav class="nav-section">
        <div class="nav-title">Views</div>
        <button class="nav-item active" data-view="all"><span>All Bookmarks</span><span id="countAll" class="badge">0</span></button>
        <button class="nav-item" data-view="favorites"><span>★ Favorites</span><span id="countFav" class="badge orange">0</span></button>
        <button class="nav-item" data-view="due"><span>📅 Due Calendar</span><span id="countDue" class="badge red">0</span></button>
        <button class="nav-item" data-view="uncategorized"><span>Uncategorized</span><span id="countUncat" class="badge">0</span></button>
        <button class="nav-item" data-view="trash"><span>🗑 Recycle Bin</span><span id="countTrash" class="badge">0</span></button>
      </nav>
      <nav class="nav-section categories-section">
        <div class="nav-header">
          <span class="nav-title">Categories</span>
          <button id="addCategoryBtn" class="mini-btn">+ Add</button>
        </div>
        <div id="categoryList" class="category-list"></div>
      </nav>
      <div class="sidebar-footer">
        <div class="nav-title">Backup &amp; Transfer</div>
        <div class="transfer-grid">
          <a id="exportJsonBtn" class="btn-outline" href="#">Export JSON</a>
          <a id="exportYamlBtn" class="btn-outline" href="#">Export YAML</a>
          <label class="btn-outline file-label">Import File<input type="file" id="importFileInput" accept=".json,.yaml,.yml" hidden></label>
        </div>
      </div>
    </aside>
    <main class="main-area">
      <header class="topbar">
        <div class="topbar-left">
          <button id="openDrawerBtn" class="icon-btn mobile-only" aria-label="Open menu">☰</button>
          <div class="search-wrap">
            <span class="search-icon">🔍</span>
            <input type="search" id="searchInput" placeholder="Search titles, URLs, notes, contacts, phones, tags...">
          </div>
        </div>
        <div class="topbar-actions">
          <div class="view-toggle">
            <button id="gridViewBtn" class="toggle-btn active" title="Masonry Grid">⊞</button>
            <button id="listViewBtn" class="toggle-btn" title="Compact List">☰</button>
          </div>
          <button id="themeToggleBtn" class="icon-btn" title="Toggle Theme">☀️</button>
          <button id="newLinkBtn" class="btn-primary">+ Add Link</button>
        </div>
      </header>
      <section class="content-header">
        <div>
          <h1 id="viewTitle">All Bookmarks</h1>
          <p id="viewSubtitle" class="subtitle">Showing all saved resources</p>
        </div>
        <div class="stats-pills">
          <span class="stat-pill blue">Total: <strong id="statTotal">0</strong></span>
          <span class="stat-pill orange">Tracked Prices: <strong id="statPriced">0</strong></span>
          <span class="stat-pill red">With Deadlines: <strong id="statDeadlines">0</strong></span>
        </div>
      </section>
      <section id="calendarPanel" class="calendar-panel hidden">
        <div class="calendar-header">
          <button id="calPrevBtn" class="icon-btn">◀</button>
          <h3 id="calMonthLabel">Month Year</h3>
          <button id="calNextBtn" class="icon-btn">▶</button>
          <button id="calClearDateBtn" class="mini-btn">Show All Upcoming</button>
        </div>
        <div class="calendar-weekdays"><span>Mon</span><span>Tue</span><span>Wed</span><span>Thu</span><span>Fri</span><span>Sat</span><span>Sun</span></div>
        <div id="calendarGrid" class="calendar-grid"></div>
      </section>
      <section id="linksContainer" class="links-masonry"></section>
    </main>
  </div>
  <div id="linkModal" class="modal hidden">
    <div class="modal-card">
      <div class="modal-header"><h2 id="linkModalTitle">Add New Link</h2><button class="icon-btn close-modal" data-target="linkModal">✕</button></div>
      <form id="linkForm" class="modal-body">
        <input type="hidden" id="linkId">
        <div class="form-row">
          <div class="form-group flex-2">
            <label for="linkUrl">Website URL *</label>
            <div class="input-with-btn"><input type="text" id="linkUrl" required placeholder="https://example.com"><button type="button" id="fetchMetaBtn" class="btn-secondary">Auto-Fill</button></div>
          </div>
          <div class="form-group flex-1"><label for="linkCategory">Category</label><select id="linkCategory"></select></div>
        </div>
        <div class="form-row">
          <div class="form-group flex-2"><label for="linkTitle">Title *</label><input type="text" id="linkTitle" required placeholder="Resource name"></div>
          <div class="form-group flex-1"><label for="linkDueDate">Due Date (Calendar)</label><input type="date" id="linkDueDate"></div>
        </div>
        <div class="form-group"><label for="linkDesc">Description</label><input type="text" id="linkDesc" placeholder="Short summary of the page"></div>
        <div class="form-group"><label for="linkObs">Personal Observation &amp; Details</label><textarea id="linkObs" rows="3" placeholder="Detailed notes, order numbers, specs, reminders..."></textarea></div>
        <div class="form-row">
          <div class="form-group flex-1"><label for="linkPrice">Price</label><input type="number" step="0.01" id="linkPrice" placeholder="0.00"></div>
          <div class="form-group flex-1">
            <label for="linkCurrency">Currency</label>
            <select id="linkCurrency"><option value="CZK">CZK</option><option value="EUR">EUR</option><option value="USD">USD</option><option value="GBP">GBP</option></select>
          </div>
          <div class="form-group flex-2"><label for="linkTags">Tags (comma separated)</label><input type="text" id="linkTags" placeholder="hardware, quote, urgent"></div>
        </div>
        <div class="form-row">
          <div class="form-group flex-1"><label for="linkContactName">Contact / Company</label><input type="text" id="linkContactName" placeholder="Jan Novák / ACME"></div>
          <div class="form-group flex-1"><label for="linkContactPhone">Phone Number</label><input type="tel" id="linkContactPhone" placeholder="+420 123 456 789"></div>
          <div class="form-group flex-1"><label for="linkContactEmail">Email</label><input type="email" id="linkContactEmail" placeholder="info@example.cz"></div>
        </div>
        <div class="form-group">
          <label for="linkScreenshots">Attach Screenshots (PNG, JPG, WEBP)</label>
          <input type="file" id="linkScreenshots" accept="image/*" multiple>
          <div id="existingScreenshots" class="existing-shots"></div>
        </div>
        <div class="form-row align-center">
          <label class="checkbox-label"><input type="checkbox" id="linkFavorite"><span>Pin to Favorites</span></label>
          <div class="modal-actions"><button type="button" class="btn-outline close-modal" data-target="linkModal">Cancel</button><button type="submit" class="btn-primary">Save Link</button></div>
        </div>
      </form>
    </div>
  </div>
  <div id="categoryModal" class="modal hidden">
    <div class="modal-card small">
      <div class="modal-header"><h2 id="catModalTitle">New Category</h2><button class="icon-btn close-modal" data-target="categoryModal">✕</button></div>
      <form id="categoryForm" class="modal-body">
        <input type="hidden" id="catId">
        <div class="form-group"><label for="catName">Category Name *</label><input type="text" id="catName" required placeholder="e.g., Suppliers, Home, Tools"></div>
        <div class="form-group">
          <label>Accent Color</label>
          <div class="color-swatches">
            <label><input type="radio" name="catColor" value="#60a5fa" checked><span style="background:#60a5fa"></span></label>
            <label><input type="radio" name="catColor" value="#fb923c"><span style="background:#fb923c"></span></label>
            <label><input type="radio" name="catColor" value="#f87171"><span style="background:#f87171"></span></label>
            <label><input type="radio" name="catColor" value="#34d399"><span style="background:#34d399"></span></label>
            <label><input type="radio" name="catColor" value="#c084fc"><span style="background:#c084fc"></span></label>
          </div>
        </div>
        <div class="modal-actions"><button type="button" class="btn-outline close-modal" data-target="categoryModal">Cancel</button><button type="submit" class="btn-primary">Save Category</button></div>
      </form>
    </div>
  </div>
  <div id="priceModal" class="modal hidden">
    <div class="modal-card small">
      <div class="modal-header"><h2>Price History</h2><button class="icon-btn close-modal" data-target="priceModal">✕</button></div>
      <div id="priceHistoryBody" class="modal-body"></div>
    </div>
  </div>
  <div id="lightboxModal" class="modal hidden">
cat << 'EOF' > /var/www/html/vault/static/style.css
:root {
  --bg-main: #13151c; --bg-sidebar: #181b24; --bg-card: #1e222d; --bg-card-hover: #252a37;
  --bg-input: #141720; --border: #2c3242; --text-main: #f1f5f9; --text-muted: #94a3b8;
  --accent-blue: #60a5fa; --accent-blue-soft: rgba(96, 165, 250, 0.16);
  --accent-orange: #fb923c; --accent-orange-soft: rgba(251, 146, 60, 0.16);
  --accent-red: #f87171; --accent-red-soft: rgba(248, 113, 113, 0.16);
  --radius: 12px; --shadow: 0 8px 24px rgba(0, 0, 0, 0.35);
}
[data-theme="light"] {
  --bg-main: #f3f5f9; --bg-sidebar: #ffffff; --bg-card: #ffffff; --bg-card-hover: #f8fafc;
  --bg-input: #f1f5f9; --border: #e2e8f0; --text-main: #0f172a; --text-muted: #64748b;
  --accent-blue: #2563eb; --accent-blue-soft: rgba(37, 99, 235, 0.12);
  --accent-orange: #ea580c; --accent-orange-soft: rgba(234, 88, 12, 0.12);
  --accent-red: #dc2626; --accent-red-soft: rgba(220, 38, 38, 0.12);
  --shadow: 0 4px 16px rgba(15, 23, 42, 0.08);
}
* { box-sizing: border-box; margin: 0; padding: 0; }
body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Inter, sans-serif; background: var(--bg-main); color: var(--text-main); line-height: 1.5; overflow-x: hidden; }
.app-shell { display: flex; min-height: 100vh; }
.sidebar { width: 270px; background: var(--bg-sidebar); border-right: 1px solid var(--border); padding: 18px 14px; display: flex; flex-direction: column; gap: 18px; position: sticky; top: 0; height: 100vh; overflow-y: auto; z-index: 40; }
.brand { display: flex; align-items: center; gap: 10px; padding: 0 6px; }
.brand-logo { width: 34px; height: 34px; border-radius: 9px; background: linear-gradient(135deg, var(--accent-blue), var(--accent-orange)); color: #fff; font-weight: 800; display: grid; place-items: center; font-size: 0.95rem; }
.brand-name { font-size: 1.2rem; font-weight: 700; letter-spacing: -0.02em; flex: 1; }
.profile-box { background: var(--bg-input); border: 1px solid var(--border); border-radius: 10px; padding: 10px; }
.profile-box label { display: block; font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.05em; color: var(--text-muted); margin-bottom: 6px; }
.profile-controls { display: flex; gap: 6px; }
.profile-controls select { flex: 1; background: var(--bg-card); color: var(--text-main); border: 1px solid var(--border); border-radius: 7px; padding: 6px 8px; font-size: 0.88rem; }
.nav-section { display: flex; flex-direction: column; gap: 4px; }
.nav-header { display: flex; justify-content: space-between; align-items: center; padding: 0 8px 4px; }
.nav-title { font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.06em; color: var(--text-muted); padding: 0 8px 4px; }
.nav-header .nav-title { padding: 0; }
.nav-item { display: flex; align-items: center; justify-content: space-between; background: transparent; border: none; color: var(--text-main); padding: 9px 10px; border-radius: 8px; font-size: 0.9rem; cursor: pointer; text-align: left; }
.nav-item:hover { background: var(--bg-card-hover); }
.nav-item.active { background: var(--accent-blue-soft); color: var(--accent-blue); font-weight: 600; }
.badge { font-size: 0.75rem; padding: 2px 7px; border-radius: 99px; background: var(--bg-input); color: var(--text-muted); }
.badge.orange { background: var(--accent-orange-soft); color: var(--accent-orange); }
.badge.red { background: var(--accent-red-soft); color: var(--accent-red); }
.category-list { display: flex; flex-direction: column; gap: 3px; }
.cat-row { display: flex; align-items: center; border-radius: 8px; padding-right: 4px; }
.cat-row:hover { background: var(--bg-card-hover); }
.cat-row.active { background: var(--accent-orange-soft); }
.cat-btn { flex: 1; display: flex; align-items: center; gap: 8px; background: none; border: none; color: var(--text-main); padding: 8px 10px; font-size: 0.88rem; cursor: pointer; text-align: left; overflow: hidden; }
.cat-dot { width: 10px; height: 10px; border-radius: 50%; flex-shrink: 0; }
.cat-name { flex: 1; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.cat-actions { display: flex; gap: 2px; opacity: 0.6; }
.cat-row:hover .cat-actions { opacity: 1; }
.sidebar-footer { margin-top: auto; padding-top: 12px; border-top: 1px solid var(--border); }
.transfer-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; }
.transfer-grid .file-label { grid-column: span 2; text-align: center; }
.main-area { flex: 1; display: flex; flex-direction: column; min-width: 0; }
.topbar { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 14px 24px; background: var(--bg-sidebar); border-bottom: 1px solid var(--border); position: sticky; top: 0; z-index: 30; }
.topbar-left { display: flex; align-items: center; gap: 10px; flex: 1; max-width: 620px; }
.search-wrap { position: relative; flex: 1; }
.search-icon { position: absolute; left: 12px; top: 50%; transform: translateY(-50%); font-size: 0.85rem; opacity: 0.7; }
.search-wrap input { width: 100%; background: var(--bg-input); border: 1px solid var(--border); color: var(--text-main); padding: 9px 12px 9px 34px; border-radius: 9px; font-size: 0.9rem; }
.search-wrap input:focus { outline: none; border-color: var(--accent-blue); }
.topbar-actions { display: flex; align-items: center; gap: 8px; }
.view-toggle { display: flex; background: var(--bg-input); border: 1px solid var(--border); border-radius: 8px; overflow: hidden; }
.toggle-btn { background: none; border: none; color: var(--text-muted); padding: 7px 10px; cursor: pointer; }
.toggle-btn.active { background: var(--accent-blue-soft); color: var(--accent-blue); }
.btn-primary { background: linear-gradient(135deg, var(--accent-blue), #3b82f6); color: #fff; border: none; padding: 9px 15px; border-radius: 9px; font-weight: 600; font-size: 0.88rem; cursor: pointer; white-space: nowrap; }
.btn-secondary { background: var(--accent-orange-soft); color: var(--accent-orange); border: 1px solid var(--accent-orange); padding: 8px 12px; border-radius: 8px; font-weight: 600; font-size: 0.85rem; cursor: pointer; }
.btn-outline { background: var(--bg-input); color: var(--text-main); border: 1px solid var(--border); padding: 7px 11px; border-radius: 8px; font-size: 0.82rem; text-decoration: none; cursor: pointer; display: inline-block; text-align: center; }
.btn-outline:hover { border-color: var(--accent-blue); }
.icon-btn { background: var(--bg-input); border: 1px solid var(--border); color: var(--text-main); width: 34px; height: 34px; border-radius: 8px; display: inline-grid; place-items: center; cursor: pointer; }
.icon-btn.accent-blue { color: var(--accent-blue); }
.icon-btn.accent-red { color: var(--accent-red); }
.mini-btn { background: var(--accent-blue-soft); color: var(--accent-blue); border: none; padding: 3px 8px; border-radius: 6px; font-size: 0.78rem; font-weight: 600; cursor: pointer; }
.content-header { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 12px; padding: 20px 24px 10px; }
.content-header h1 { font-size: 1.4rem; font-weight: 700; }
.subtitle { font-size: 0.85rem; color: var(--text-muted); }
.stats-pills { display: flex; flex-wrap: wrap; gap: 8px; }
.stat-pill { font-size: 0.8rem; padding: 5px 11px; border-radius: 99px; border: 1px solid var(--border); }
.stat-pill.blue { background: var(--accent-blue-soft); color: var(--accent-blue); border-color: rgba(96, 165, 250, 0.3); }
.stat-pill.orange { background: var(--accent-orange-soft); color: var(--accent-orange); border-color: rgba(251, 146, 60, 0.3); }
.stat-pill.red { background: var(--accent-red-soft); color: var(--accent-red); border-color: rgba(248, 113, 113, 0.3); }
.calendar-panel { margin: 10px 24px 6px; background: var(--bg-card); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px; }
.calendar-header { display: flex; align-items: center; gap: 12px; margin-bottom: 12px; }
.calendar-header h3 { flex: 1; font-size: 1rem; }
.calendar-weekdays, .calendar-grid { display: grid; grid-template-columns: repeat(7, 1fr); gap: 6px; }
.calendar-weekdays span { text-align: center; font-size: 0.75rem; color: var(--text-muted); font-weight: 600; }
.cal-day { background: var(--bg-input); border: 1px solid var(--border); border-radius: 8px; min-height: 54px; padding: 6px; display: flex; flex-direction: column; justify-content: space-between; cursor: pointer; font-size: 0.82rem; }
.cal-day.empty { background: transparent; border-color: transparent; cursor: default; }
.cal-day.has-due { border-color: var(--accent-red); background: var(--accent-red-soft); }
.cal-day.selected { outline: 2px solid var(--accent-blue); }
.cal-dot { font-size: 0.72rem; font-weight: 700; color: var(--accent-red); }
.links-masonry { column-count: 3; column-gap: 18px; padding: 16px 24px 40px; }
.links-list { display: flex; flex-direction: column; gap: 12px; padding: 16px 24px 40px; }
.bookmark-card { break-inside: avoid; background: var(--bg-card); border: 1px solid var(--border); border-radius: var(--radius); padding: 16px; margin-bottom: 18px; box-shadow: var(--shadow); display: flex; flex-direction: column; gap: 10px; }
.links-list .bookmark-card { margin-bottom: 0; }
.bookmark-card:hover { border-color: var(--accent-blue); }
.card-top { display: flex; align-items: flex-start; gap: 10px; }
.favicon { width: 28px; height: 28px; border-radius: 7px; background: var(--bg-input); padding: 3px; object-fit: contain; flex-shrink: 0; }
.card-title-wrap { flex: 1; min-width: 0; }
.card-title { color: var(--text-main); font-weight: 600; font-size: 0.98rem; text-decoration: none; display: block; word-break: break-word; }
.card-title:hover { color: var(--accent-blue); }
.card-domain { font-size: 0.78rem; color: var(--accent-blue); display: block; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.card-desc { font-size: 0.86rem; color: var(--text-muted); }
.card-obs { background: var(--bg-input); border-left: 3px solid var(--accent-orange); padding: 8px 10px; border-radius: 6px; font-size: 0.84rem; white-space: pre-wrap; }
.card-chips { display: flex; flex-wrap: wrap; gap: 6px; }
.chip { font-size: 0.76rem; padding: 3px 8px; border-radius: 6px; font-weight: 600; display: inline-flex; align-items: center; gap: 4px; text-decoration: none; }
.chip.price { background: var(--accent-orange-soft); color: var(--accent-orange); cursor: pointer; }
.chip.due { background: var(--accent-red-soft); color: var(--accent-red); }
.chip.contact { background: var(--accent-blue-soft); color: var(--accent-blue); }
.chip.tag { background: var(--bg-input); color: var(--text-muted); border: 1px solid var(--border); }
.card-shots { display: grid; grid-template-columns: repeat(auto-fit, minmax(90px, 1fr)); gap: 6px; }
.card-shots img { width: 100%; height: 110px; object-fit: cover; border-radius: 8px; border: 1px solid var(--border); cursor: zoom-in; }
.card-footer { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding-top: 8px; border-top: 1px solid var(--border); font-size: 0.75rem; color: var(--text-muted); }
.cat-pill { padding: 2px 8px; border-radius: 99px; font-weight: 600; font-size: 0.74rem; color: #fff; }
.card-actions { display: flex; gap: 4px; }
.card-actions button { background: none; border: none; color: var(--text-muted); cursor: pointer; padding: 4px; border-radius: 5px; font-size: 0.9rem; }
.card-actions button:hover { background: var(--bg-input); color: var(--text-main); }
.card-actions button.fav-active { color: var(--accent-orange); }
.modal { position: fixed; inset: 0; background: rgba(0, 0, 0, 0.7); display: grid; place-items: center; padding: 16px; z-index: 60; }
.modal.hidden, .hidden { display: none !important; }
.modal-card { background: var(--bg-card); border: 1px solid var(--border); border-radius: var(--radius); width: 100%; max-width: 680px; max-height: 90vh; overflow-y: auto; box-shadow: var(--shadow); }
.modal-card.small { max-width: 420px; }
.modal-header { display: flex; justify-content: space-between; align-items: center; padding: 16px 20px; border-bottom: 1px solid var(--border); }
.modal-body { padding: 18px 20px; display: flex; flex-direction: column; gap: 14px; }
.form-row { display: flex; gap: 12px; flex-wrap: wrap; }
.flex-1 { flex: 1; min-width: 140px; }
.flex-2 { flex: 2; min-width: 220px; }
.form-group { display: flex; flex-direction: column; gap: 5px; }
.form-group label { font-size: 0.8rem; font-weight: 600; color: var(--text-muted); }
.form-group input, .form-group select, .form-group textarea { background: var(--bg-input); border: 1px solid var(--border); color: var(--text-main); padding: 9px 11px; border-radius: 8px; font-size: 0.9rem; font-family: inherit; }
.input-with-btn { display: flex; gap: 6px; }
.input-with-btn input { flex: 1; }
.align-center { align-items: center; justify-content: space-between; }
.checkbox-label { display: flex; align-items: center; gap: 8px; font-size: 0.88rem; cursor: pointer; }
.modal-actions { display: flex; gap: 8px; justify-content: flex-end; }
.color-swatches { display: flex; gap: 10px; }
.color-swatches input { display: none; }
.color-swatches span { width: 28px; height: 28px; border-radius: 50%; display: inline-block; cursor: pointer; border: 2px solid transparent; }
.color-swatches input:checked + span { border-color: #fff; transform: scale(1.15); }
.existing-shots { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 6px; }
.shot-thumb-edit { position: relative; width: 72px; height: 72px; }
.shot-thumb-edit img { width: 100%; height: 100%; object-fit: cover; border-radius: 6px; }
.shot-thumb-edit button { position: absolute; top: -6px; right: -6px; background: var(--accent-red); color: #fff; border: none; border-radius: 50%; width: 20px; height: 20px; font-size: 0.7rem; cursor: pointer; }
.lightbox-wrap { position: relative; max-width: 92vw; max-height: 90vh; }
.lightbox-wrap img { max-width: 100%; max-height: 88vh; border-radius: 10px; }
.lightbox-close { position: absolute; top: 10px; right: 10px; background: rgba(0, 0, 0, 0.75); color: #fff; }
.mobile-only { display: none; }
@media (max-width: 1100px) { .links-masonry { column-count: 2; } }
@media (max-width: 768px) {
  .mobile-only { display: inline-grid; }
  .sidebar { position: fixed; left: -290px; transition: left 0.22s ease; }
  .sidebar.open { left: 0; }
  .drawer-backdrop.open { position: fixed; inset: 0; background: rgba(0, 0, 0, 0.55); z-index: 35; }
  .topbar { padding: 12px 14px; }
  .content-header, .links-masonry, .links-list { padding-left: 14px; padding-right: 14px; }
  .links-masonry { column-count: 1; }
}
EOF
cat << 'EOF' > /var/www/html/vault/static/app.js
const API = "/vault/api";
const state = { profiles: [], profileId: 1, categories: [], links: [], trashLinks: [], view: "all", categoryId: null, search: "", layout: "masonry", calDate: new Date(), selectedDate: null };
const $ = (s) => document.querySelector(s);
const $$ = (s) => document.querySelectorAll(s);
const esc = (s) => String(s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const getDomain = (u) => { try { return new URL(u).hostname.replace(/^www\./, ""); } catch { return u; } };
const faviconUrl = (u) => `https://google.com{encodeURIComponent(getDomain(u))}&sz=64`;

document.addEventListener("DOMContentLoaded", async () => {
  const saved = localStorage.getItem("lv_theme") || "dark";
  document.documentElement.setAttribute("data-theme", saved);
  $("#themeToggleBtn").textContent = saved === "dark" ? "☀️" : "🌙";
  bindEvents();
  await loadProfiles();
  await refreshAll();
});

async function refreshAll() {
  await Promise.all([loadCategories(), loadLinks()]);
  $("#exportJsonBtn").href = `${API}/export/json?profile_id=${state.profileId}`;
  $("#exportYamlBtn").href = `${API}/export/yaml?profile_id=${state.profileId}`;
  renderSidebarCounts();
  if (state.view === "due") renderCalendar();
  renderLinks();
}

async function loadProfiles() {
  state.profiles = await (await fetch(`${API}/profiles`)).json();
  $("#profileSelect").innerHTML = state.profiles.map((p) => `<option value="${p.id}">${esc(p.name)}</option>`).join("");
  const savedPid = Number(localStorage.getItem("lv_profile"));
  state.profileId = state.profiles.some((p) => p.id === savedPid) ? savedPid : (state.profiles[0]?.id || 1);
  $("#profileSelect").value = state.profileId;
}

async function loadCategories() {
  state.categories = await (await fetch(`${API}/categories?profile_id=${state.profileId}`)).json();
  $("#categoryList").innerHTML = state.categories.map((c) => `
    <div class="cat-row ${state.view === "category" && state.categoryId === c.id ? "active" : ""}">
      <button class="cat-btn" data-cid="${c.id}"><span class="cat-dot" style="background:${esc(c.color)}"></span><span class="cat-name">${esc(c.name)}</span><span class="badge">${c.link_count}</span></button>
      <div class="cat-actions"><button class="mini-btn edit-cat" data-cid="${c.id}">✎</button><button class="mini-btn del-cat" data-cid="${c.id}">✕</button></div>
    </div>`).join("");
  $("#linkCategory").innerHTML = `<option value="">-- Uncategorized --</option>` + state.categories.map((c) => `<option value="${c.id}">${esc(c.name)}</option>`).join("");
}

async function loadLinks() {
  const [a, t] = await Promise.all([fetch(`${API}/links?profile_id=${state.profileId}&trash=0`), fetch(`${API}/links?profile_id=${state.profileId}&trash=1`)]);
  state.links = await a.json();
  state.trashLinks = await t.json();
}

function renderSidebarCounts() {
  const all = state.links;
  $("#countAll").textContent = all.length;
  $("#countFav").textContent = all.filter((l) => l.is_favorite).length;
  $("#countDue").textContent = all.filter((l) => l.due_date).length;
  $("#countUncat").textContent = all.filter((l) => !l.category_id).length;
  $("#countTrash").textContent = state.trashLinks.length;
  $("#statTotal").textContent = all.length;
  $("#statPriced").textContent = all.filter((l) => l.price !== null && l.price !== "").length;
  $("#statDeadlines").textContent = all.filter((l) => l.due_date).length;
}

function getFilteredLinks() {
  let pool = state.view === "trash" ? state.trashLinks : state.links;
  if (state.view === "favorites") pool = pool.filter((l) => l.is_favorite);
  else if (state.view === "due") {
    pool = pool.filter((l) => l.due_date && (!state.selectedDate || l.due_date === state.selectedDate)).sort((a, b) => a.due_date.localeCompare(b.due_date));
  } else if (state.view === "uncategorized") pool = pool.filter((l) => !l.category_id);
  else if (state.view === "category" && state.categoryId) pool = pool.filter((l) => l.category_id === state.categoryId);
  const q = state.search.trim().toLowerCase();
  return q ? pool.filter((l) => [l.title, l.url, l.description, l.observation, l.category_name, l.contact_name, l.contact_phone, l.contact_email, l.tags].filter(Boolean).some((f) => f.toLowerCase().includes(q))) : pool;
}

function renderLinks() {
  const container = $("#linksContainer");
  container.className = state.layout === "masonry" ? "links-masonry" : "links-list";
  const items = getFilteredLinks();
  if (!items.length) { container.innerHTML = `<p class="subtitle">No links match this view.</p>`; return; }
  container.innerHTML = items.map((l) => {
    const tags = (l.tags || "").split(",").map((t) => t.trim()).filter(Boolean);
    const shots = (l.screenshots || []).length ? `<div class="card-shots">${l.screenshots.map((s) => `<img src="/vault/uploads/${esc(s.filename)}" data-full="/vault/uploads/${esc(s.filename)}" alt="">`).join("")}</div>` : "";
    return `
      <article class="bookmark-card" data-id="${l.id}">
        <div class="card-top"><img class="favicon" src="${faviconUrl(l.url)}" alt=""><div class="card-title-wrap"><a class="card-title" href="${esc(l.url)}" target="_blank" rel="noopener">${esc(l.title)}</a><span class="card-domain">${esc(getDomain(l.url))}</span></div></div>
        ${l.description ? `<p class="card-desc">${esc(l.description)}</p>` : ""}
        ${l.observation ? `<div class="card-obs">${esc(l.observation)}</div>` : ""}
        <div class="card-chips">
          ${l.price !== null && l.price !== "" ? `<span class="chip price show-prices" data-id="${l.id}">💰 ${esc(l.price)} ${esc(l.currency)}</span>` : ""}
          ${l.due_date ? `<span class="chip due">📅 Due: ${esc(l.due_date)}</span>` : ""}
          ${l.contact_name ? `<span class="chip contact">👤 ${esc(l.contact_name)}</span>` : ""}
          ${l.contact_phone ? `<a class="chip contact" href="tel:${esc(l.contact_phone)}">📞 ${esc(l.contact_phone)}</a>` : ""}
          ${l.contact_email ? `<a class="chip contact" href="mailto:${esc(l.contact_email)}">✉️ ${esc(l.contact_email)}</a>` : ""}
          ${tags.map((t) => `<span class="chip tag">#${esc(t)}</span>`).join("")}
        </div>
        ${shots}
        <div class="card-footer">
          <div>${l.category_name ? `<span class="cat-pill" style="background:${esc(l.category_color || "#60a5fa")}">${esc(l.category_name)}</span>` : `<span>Uncategorized</span>`} · ${esc(l.created_at.slice(0, 10))}</div>
          <div class="card-actions">${state.view === "trash"
            ? `<button class="restore-link" data-id="${l.id}">♻️</button><button class="perm-del-link" data-id="${l.id}">❌</button>`
            : `<button class="fav-link ${l.is_favorite ? "fav-active" : ""}" data-id="${l.id}">★</button><button class="edit-link" data-id="${l.id}">✎</button><button class="del-link" data-id="${l.id}">🗑</button>`}</div>
        </div>
      </article>`;
  }).join("");
}
function renderCalendar() {
  const year = state.calDate.getFullYear(), month = state.calDate.getMonth();
  $("#calMonthLabel").textContent = state.calDate.toLocaleDateString("en-US", { month: "long", year: "numeric" });
  const dueCounts = {};
  state.links.forEach((l) => { if (l.due_date) dueCounts[l.due_date] = (dueCounts[l.due_date] || 0) + 1; });
  const startOffset = (new Date(year, month, 1).getDay() + 6) % 7;
  const daysInMonth = new Date(year, month + 1, 0).getDate();
  let html = `<div class="cal-day empty"></div>`.repeat(startOffset);
  for (let d = 1; d <= daysInMonth; d++) {
    const iso = `${year}-${String(month + 1).padStart(2, "0")}-${String(d).padStart(2, "0")}`;
    const c = dueCounts[iso] || 0;
    html += `<div class="cal-day ${c ? "has-due" : ""} ${state.selectedDate === iso ? "selected" : ""}" data-date="${iso}"><span>${d}</span>${c ? `<span class="cal-dot">${c} due</span>` : ""}</div>`;
  }
  $("#calendarGrid").innerHTML = html;
}

function bindEvents() {
  const closeDrawer = () => { $("#sidebar").classList.remove("open"); $("#drawerBackdrop").classList.remove("open"); };
  $("#openDrawerBtn").onclick = () => { $("#sidebar").classList.add("open"); $("#drawerBackdrop").classList.add("open"); };
  $("#closeDrawerBtn").onclick = $("#drawerBackdrop").onclick = closeDrawer;
  $("#themeToggleBtn").onclick = () => {
    const next = document.documentElement.getAttribute("data-theme") === "dark" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", next); localStorage.setItem("lv_theme", next);
    $("#themeToggleBtn").textContent = next === "dark" ? "☀️" : "🌙";
  };
  $("#gridViewBtn").onclick = () => { state.layout = "masonry"; $("#gridViewBtn").classList.add("active"); $("#listViewBtn").classList.remove("active"); renderLinks(); };
  $("#listViewBtn").onclick = () => { state.layout = "list"; $("#listViewBtn").classList.add("active"); $("#gridViewBtn").classList.remove("active"); renderLinks(); };
  $("#searchInput").oninput = (e) => { state.search = e.target.value; renderLinks(); };
  $$(".nav-item[data-view]").forEach((btn) => {
    btn.onclick = () => {
      $$(".nav-item, .cat-row").forEach((el) => el.classList.remove("active")); btn.classList.add("active");
      state.view = btn.dataset.view; state.categoryId = null; state.selectedDate = null;
      $("#viewTitle").textContent = btn.firstElementChild.textContent;
      $("#calendarPanel").classList.toggle("hidden", state.view !== "due");
      if (state.view === "due") renderCalendar();
      renderLinks(); closeDrawer();
    };
  });
  $("#calPrevBtn").onclick = () => { state.calDate.setMonth(state.calDate.getMonth() - 1); renderCalendar(); };
  $("#calNextBtn").onclick = () => { state.calDate.setMonth(state.calDate.getMonth() + 1); renderCalendar(); };
  $("#calClearDateBtn").onclick = () => { state.selectedDate = null; renderCalendar(); renderLinks(); };
  $("#calendarGrid").onclick = (e) => {
    const cell = e.target.closest(".cal-day[data-date]"); if (!cell) return;
    state.selectedDate = state.selectedDate === cell.dataset.date ? null : cell.dataset.date;
    renderCalendar(); renderLinks();
  };
  $("#profileSelect").onchange = async (e) => { state.profileId = Number(e.target.value); localStorage.setItem("lv_profile", state.profileId); await refreshAll(); };
  $("#addProfileBtn").onclick = async () => {
    const name = prompt("New profile name:"); if (!name) return;
    const res = await fetch(`${API}/profiles`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ name }) });
    if (res.ok) { const c = await res.json(); localStorage.setItem("lv_profile", c.id); await loadProfiles(); await refreshAll(); }
  };
  $("#delProfileBtn").onclick = async () => {
    if (!confirm("Delete this profile and all its links?")) return;
    const res = await fetch(`${API}/profiles/${state.profileId}`, { method: "DELETE" });
    if (res.ok) { localStorage.removeItem("lv_profile"); await loadProfiles(); await refreshAll(); } else alert("Cannot delete the last remaining profile.");
  };
  $("#addCategoryBtn").onclick = () => { $("#catModalTitle").textContent = "New Category"; $("#catId").value = ""; $("#catName").value = ""; $("#categoryModal").classList.remove("hidden"); };
  $("#categoryForm").onsubmit = async (e) => {
    e.preventDefault(); const cid = $("#catId").value;
    const color = document.querySelector('input[name="catColor"]:checked')?.value || "#60a5fa";
    await fetch(cid ? `${API}/categories/${cid}` : `${API}/categories`, { method: cid ? "PUT" : "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ profile_id: state.profileId, name: $("#catName").value, color }) });
    $("#categoryModal").classList.add("hidden"); await refreshAll();
  };
  $("#categoryList").onclick = async (e) => {
    const catBtn = e.target.closest(".cat-btn"), editBtn = e.target.closest(".edit-cat"), delBtn = e.target.closest(".del-cat");
    if (catBtn) {
      $$(".nav-item, .cat-row").forEach((el) => el.classList.remove("active")); catBtn.closest(".cat-row").classList.add("active");
      state.view = "category"; state.categoryId = Number(catBtn.dataset.cid);
      const cat = state.categories.find((c) => c.id === state.categoryId);
      $("#viewTitle").textContent = cat ? cat.name : "Category"; $("#calendarPanel").classList.add("hidden"); renderLinks(); closeDrawer();
    } else if (editBtn) {
      const cat = state.categories.find((c) => c.id === Number(editBtn.dataset.cid));
      if (cat) { $("#catModalTitle").textContent = "Edit Category"; $("#catId").value = cat.id; $("#catName").value = cat.name; $("#categoryModal").classList.remove("hidden"); }
    } else if (delBtn && confirm("Delete category? Links will move to Uncategorized.")) {
      await fetch(`${API}/categories/${delBtn.dataset.cid}`, { method: "DELETE" });
      if (state.categoryId === Number(delBtn.dataset.cid)) state.view = "all"; await refreshAll();
    }
  };
  $("#newLinkBtn").onclick = () => openLinkModal();
  $("#fetchMetaBtn").onclick = async () => {
    const url = $("#linkUrl").value.trim(); if (!url) return; $("#fetchMetaBtn").textContent = "...";
    const meta = await (await fetch(`${API}/fetch-meta`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ url }) })).json();
    if (meta.title && !$("#linkTitle").value) $("#linkTitle").value = meta.title;
    if (meta.description && !$("#linkDesc").value) $("#linkDesc").value = meta.description;
    $("#fetchMetaBtn").textContent = "Auto-Fill";
  };
