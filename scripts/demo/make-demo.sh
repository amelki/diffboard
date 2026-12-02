#!/bin/bash
# Builds a fake environment for screenshots: two small repos with worktrees and pending changes,
# plus Claude sessions and transcripts that point at them. Nothing real is read.
#   scripts/demo/make-demo.sh /tmp/diffboard-demo
#   scripts/demo/run-demo.sh /tmp/diffboard-demo
set -euo pipefail
DIR="${1:?usage: make-demo.sh <dir>}"
rm -rf "$DIR"
mkdir -p "$DIR/Code" "$DIR/remotes" "$DIR/claude-sessions/demo-account/demo-org" "$DIR/claude-projects/demo" "$DIR/cache"
DIR="$(cd "$DIR" && pwd -P)"
CODE="$DIR/Code"
G=(git -c user.name="Demo" -c user.email="demo@example.com" -c init.defaultBranch=main -c commit.gpgsign=false)

w() { mkdir -p "$(dirname "$1")"; cat > "$1"; }

# ---------------------------------------------------------------- acme-shop
R="$CODE/acme-shop"
mkdir -p "$R" && cd "$R" && "${G[@]}" init -q
w README.md <<'EOF'
# Acme Shop

A small storefront: a TypeScript front end and a Python API.

## Run

    npm install && npm run dev
    python -m server.app
EOF
w .gitignore <<'EOF'
node_modules/
.env.local
__pycache__/
.claude/
EOF
w package.json <<'EOF'
{
  "name": "acme-shop",
  "version": "2.3.0",
  "scripts": { "dev": "vite", "build": "vite build", "test": "vitest" },
  "dependencies": { "react": "18.3.1", "react-dom": "18.3.1" }
}
EOF
w src/api/cart.ts <<'EOF'
export type CartItem = { sku: string; name: string; price: number; quantity: number };

export async function fetchCart(userId: string): Promise<CartItem[]> {
  const response = await fetch(`/api/carts/${userId}`);
  if (!response.ok) throw new Error(`Cart unavailable (${response.status})`);
  return response.json();
}

export function cartTotal(items: CartItem[]): number {
  return items.reduce((sum, item) => sum + item.price * item.quantity, 0);
}
EOF
w src/components/CartDrawer.tsx <<'EOF'
import { useEffect, useState } from "react";
import { CartItem, cartTotal, fetchCart } from "../api/cart";

export function CartDrawer({ userId, open }: { userId: string; open: boolean }) {
  const [items, setItems] = useState<CartItem[]>([]);

  useEffect(() => {
    if (open) fetchCart(userId).then(setItems);
  }, [open, userId]);

  return (
    <aside className="drawer">
      <h2>Your cart</h2>
      <ul>
        {items.map((item) => (
          <li key={item.sku}>
            {item.name} × {item.quantity}
          </li>
        ))}
      </ul>
      <p className="total">Total: {cartTotal(items).toFixed(2)} €</p>
    </aside>
  );
}
EOF
w server/app.py <<'EOF'
from flask import Flask, jsonify

from server.payments import charge

app = Flask(__name__)


@app.post("/api/checkout/<cart_id>")
def checkout(cart_id: str):
    receipt = charge(cart_id)
    return jsonify(receipt)
EOF
w server/payments.py <<'EOF'
from decimal import Decimal

TAX_RATE = Decimal("0.20")


def total_with_tax(amount: Decimal) -> Decimal:
    return amount * (1 + TAX_RATE)


def apply_discount(amount: Decimal, percent: int) -> Decimal:
    return amount - amount * percent / 100


def charge(cart_id: str) -> dict:
    # Calls the payment provider; stubbed in tests.
    return {"cart": cart_id, "status": "paid"}
EOF
"${G[@]}" add -A && "${G[@]}" commit -qm "Initial storefront"
"${G[@]}" clone -q --bare "$R" "$DIR/remotes/acme-shop.git"
"${G[@]}" remote add origin "$DIR/remotes/acme-shop.git"
"${G[@]}" fetch -q origin && "${G[@]}" branch -q -u origin/main main
"${G[@]}" remote set-head origin main

# A secret file, ignored by git (shows dimmed in All files).
printf 'PAYMENT_API_KEY=sk_test_placeholder\n' > .env.local

# main: work in progress from two sessions, plus an untracked note.
python3 - <<'EOF'
import re
p = "server/payments.py"
s = open(p).read()
s = s.replace('''def apply_discount(amount: Decimal, percent: int) -> Decimal:
    return amount - amount * percent / 100''', '''def apply_discount(amount: Decimal, percent: int) -> Decimal:
    discounted = amount - amount * Decimal(percent) / 100
    # Round half up to the cent, like the receipts printed in store.
    return discounted.quantize(Decimal("0.01"), rounding="ROUND_HALF_UP")''')
open(p, "w").write(s)
p = "README.md"
s = open(p).read() + '''
## What's new in 2.4

- Discounted totals are rounded to the cent.
- Webhook deliveries are retried with backoff.
'''
open(p, "w").write(s)
EOF
w docs/release-notes-2.4.md <<'EOF'
# 2.4 release notes (draft)

- Rounding fix on discounted totals
- Stripe webhook retries
EOF

# Worktree 1: cart redesign, two commits ahead plus edits in progress.
WT1="$R/.claude/worktrees/cart-redesign"
"${G[@]}" worktree add -q -b claude/cart-redesign "$WT1"
cd "$WT1"
w src/components/CartSummary.tsx <<'EOF'
import { CartItem, cartTotal } from "../api/cart";

export function CartSummary({ items }: { items: CartItem[] }) {
  const count = items.reduce((n, item) => n + item.quantity, 0);
  return (
    <footer className="cart-summary">
      <span>{count} items</span>
      <strong>{cartTotal(items).toFixed(2)} €</strong>
    </footer>
  );
}
EOF
"${G[@]}" add -A && "${G[@]}" commit -qm "Add CartSummary"
python3 - <<'EOF'
p = "src/api/cart.ts"
s = open(p).read().replace("export function cartTotal", "export const FREE_SHIPPING_FROM = 50;\n\nexport function cartTotal")
open(p, "w").write(s)
EOF
"${G[@]}" commit -qam "Free shipping threshold"
python3 - <<'EOF'
p = "src/components/CartDrawer.tsx"
s = open(p).read()
s = s.replace('import { CartItem, cartTotal, fetchCart } from "../api/cart";',
              'import { CartItem, FREE_SHIPPING_FROM, cartTotal, fetchCart } from "../api/cart";\nimport { CartSummary } from "./CartSummary";')
s = s.replace('''      <p className="total">Total: {cartTotal(items).toFixed(2)} €</p>''',
              '''      {cartTotal(items) < FREE_SHIPPING_FROM && (
        <p className="hint">Free shipping from {FREE_SHIPPING_FROM} €</p>
      )}
      <CartSummary items={items} />''')
open(p, "w").write(s)
EOF
w src/components/CartDrawer.css <<'EOF'
.drawer { width: 360px; padding: 24px; }
.hint { color: #3d8b40; font-size: 13px; }
EOF

# Worktree 2: webhook retries, staged and unstaged changes.
cd "$R"
WT2="$R/.claude/worktrees/stripe-webhooks"
"${G[@]}" worktree add -q -b claude/stripe-webhooks "$WT2"
cd "$WT2"
w server/webhooks.py <<'EOF'
import time

MAX_ATTEMPTS = 5


def deliver(event: dict, send) -> bool:
    for attempt in range(MAX_ATTEMPTS):
        if send(event):
            return True
        time.sleep(2 ** attempt)
    return False
EOF
"${G[@]}" add server/webhooks.py
python3 - <<'EOF'
p = "server/app.py"
s = open(p).read().replace("from server.payments import charge", "from server.payments import charge\nfrom server.webhooks import deliver")
s += '''

@app.post("/api/webhooks/replay/<event_id>")
def replay(event_id: str):
    return jsonify({"event": event_id, "delivered": deliver({"id": event_id}, lambda e: True)})
'''
open(p, "w").write(s)
EOF

# ---------------------------------------------------------------- pixel-notes
R2="$CODE/pixel-notes"
mkdir -p "$R2" && cd "$R2" && "${G[@]}" init -q
printf '.claude/\n.build/\n' > .gitignore
w README.md <<'EOF'
# Pixel Notes

A tiny note-taking app for macOS and iPad.
EOF
w Sources/Notes/NoteStore.swift <<'EOF'
import Foundation

@MainActor
final class NoteStore: ObservableObject {
    @Published private(set) var notes: [Note] = []

    func add(_ text: String) {
        notes.insert(Note(id: UUID(), text: text, updatedAt: .now), at: 0)
    }
}

struct Note: Identifiable, Codable {
    let id: UUID
    var text: String
    var updatedAt: Date
}
EOF
w Sources/Notes/Theme.swift <<'EOF'
import SwiftUI

enum Theme {
    static let background = Color.white
    static let text = Color.black
}
EOF
"${G[@]}" add -A && "${G[@]}" commit -qm "Notes skeleton"
"${G[@]}" clone -q --bare "$R2" "$DIR/remotes/pixel-notes.git"
"${G[@]}" remote add origin "$DIR/remotes/pixel-notes.git"
"${G[@]}" fetch -q origin && "${G[@]}" branch -q -u origin/main main
"${G[@]}" remote set-head origin main
WT3="$R2/.claude/worktrees/dark-mode"
"${G[@]}" worktree add -q -b claude/dark-mode "$WT3"
cd "$WT3"
w Sources/Notes/Theme.swift <<'EOF'
import SwiftUI

enum Theme {
    static let background = Color(nsColor: .textBackgroundColor)
    static let text = Color.primary
    static let accent = Color.orange
}
EOF

# ---------------------------------------------------------------- sessions and transcripts
NOW=$(python3 -c 'import time; print(int(time.time() * 1000))')
# Files look untouched for hours; each session's files get its own time below.
python3 - "$CODE" <<'EOF'
import os, sys, time
old = time.time() - 6 * 3600
for root, dirs, files in os.walk(sys.argv[1]):
    dirs[:] = [d for d in dirs if d != ".git"]
    for f in files:
        os.utime(os.path.join(root, f), (old, old))
EOF
SESSIONS="$DIR/claude-sessions/demo-account/demo-org"
PROJECTS="$DIR/claude-projects/demo"
n=0
session() { # title cwd worktreePath minutesAgo archived files...
  local title="$1" cwd="$2" wt="$3" ago="$4" archived="$5"; shift 5
  n=$((n + 1))
  local id cli
  id="local_demo-$(printf '%04d' $n)"
  cli="00000000-0000-4000-8000-$(printf '%012d' $n)"
  python3 - "$SESSIONS/$id.json" "$id" "$cli" "$title" "$cwd" "$wt" "$((NOW - ago * 60000))" "$archived" <<'EOF'
import json, sys
path, sid, cli, title, cwd, wt, at, archived = sys.argv[1:]
doc = {"sessionId": sid, "cliSessionId": cli, "cwd": cwd, "title": title,
       "isArchived": archived == "1", "lastActivityAt": int(at), "createdAt": int(at) - 3600000}
if wt:
    doc["worktreePath"] = wt
json.dump(doc, open(path, "w"))
EOF
  : > "$PROJECTS/$cli.jsonl"
  for f in "$@"; do
    python3 -c 'import os, sys; t = int(sys.argv[2]) / 1000; os.utime(sys.argv[1], (t, t))' "$f" "$((NOW - ago * 60000))"
    printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"%s","old_string":"","new_string":""}}]}}\n' "$f" >> "$PROJECTS/$cli.jsonl"
  done
}

R="$CODE/acme-shop"; R2="$CODE/pixel-notes"
session "⏳ [Feat] Cart drawer redesign" "$WT1" "$WT1" 2 0 "$WT1/src/components/CartDrawer.tsx" "$WT1/src/components/CartDrawer.css"
session "⏳ [Bug] Rounding error on discounted totals" "$R" "" 6 0 "$R/server/payments.py"
session "🚀 [Feat] Retry failed Stripe webhooks" "$WT2" "$WT2" 15 0 "$WT2/server/webhooks.py" "$WT2/server/app.py"
session "📤 [Docs] Release notes for 2.4" "$R" "" 40 0 "$R/README.md" "$R/docs/release-notes-2.4.md"
session "🗂️ [Explo] Search ranking ideas" "$R" "" 180 0
session "⏳ [Feat] Dark mode for the editor" "$WT3" "$WT3" 25 0 "$WT3/Sources/Notes/Theme.swift"
session "⚠️ [Bug] iCloud sync conflict on iPad" "$R2" "" 300 0
session "✅ [Chore] Bump dependencies" "$R" "" 1440 0

echo "Demo ready in $DIR"
