#!/bin/bash
# Self-capping cash-buyer top-up cron.
# Sources fresh (unmined) markets, dedups/scores, and pushes NET-NEW buyers to
# the Tranchi pool until distinct-in-pool reaches CAP. HARD CAP — never exceeds.
# Paced one rate-limit window per run; runs every 8h via LaunchAgent.

CAP=25000              # absolute ceiling — DO NOT EXCEED
PER_RUN_MAX=1500       # one ~rate-limit window per run
YIELD_PER_MKT=250      # rough net-new buyers per sourced market
MAX_MKTS_PER_RUN=6

REPO=/Users/marcmunoz/cash-buyer-scraper
DB=/Users/marcmunoz/cash-buyer-intel/buyers.db
CLI=$REPO/.venv/bin/cash-buyer-intel
QUEUE=$REPO/fresh_markets.txt
USED=$REPO/mined_markets.log
LOG=/Users/marcmunoz/cash-buyer-intel/cron_topup.log
LOCKDIR=/tmp/cashbuyer_topup.lock.d
PLIST="$HOME/Library/LaunchAgents/com.tranchi.cashbuyer-topup.plist"
export PATH="$HOME/go/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

log(){ echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# atomic single-run lock (no flock on macOS)
if ! mkdir "$LOCKDIR" 2>/dev/null; then log "another run active — skipping"; exit 0; fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT

pool(){ sqlite3 "$DB" "SELECT COUNT(DISTINCT entity_id) FROM buyer_outreach WHERE channel='tranchi_push';" 2>/dev/null; }
unpushed(){ sqlite3 "$DB" "SELECT COUNT(*) FROM buyer_entities be JOIN buyer_scores bs ON bs.entity_id=be.entity_id WHERE be.entity_id NOT IN (SELECT entity_id FROM buyer_outreach WHERE channel='tranchi_push');" 2>/dev/null; }

touch "$USED"
P=$(pool); [ -z "$P" ] && { log "DB unreadable — aborting run"; exit 1; }
REMAIN=$(( CAP - P ))
log "=== run start: pool=$P remaining=$REMAIN ==="

# HARD CAP: stop and disable the cron once we hit the ceiling
if [ "$REMAIN" -le 0 ]; then
  log "CAP $CAP reached (pool=$P) — unloading cron, done."
  launchctl unload "$PLIST" 2>/dev/null
  exit 0
fi

PUSH_N=$REMAIN; [ "$PUSH_N" -gt "$PER_RUN_MAX" ] && PUSH_N=$PER_RUN_MAX

# Source fresh markets only if we don't already have enough net-new candidates.
HAVE=$(unpushed); [ -z "$HAVE" ] && HAVE=0
if [ "$HAVE" -lt "$PUSH_N" ]; then
  NEED=$(( PUSH_N - HAVE ))
  NMKT=$(( (NEED + YIELD_PER_MKT - 1) / YIELD_PER_MKT ))
  [ "$NMKT" -gt "$MAX_MKTS_PER_RUN" ] && NMKT=$MAX_MKTS_PER_RUN
  [ "$NMKT" -lt 1 ] && NMKT=1
  log "have $HAVE candidates, need $PUSH_N -> sourcing up to $NMKT fresh market(s)"
  SOURCED=0
  for i in $(seq 1 "$NMKT"); do
    MKT=$(grep -vxF -f "$USED" "$QUEUE" 2>/dev/null | head -1)
    [ -z "$MKT" ] && { log "fresh-market queue EXHAUSTED"; break; }
    log "sourcing: $MKT"
    if "$CLI" sync-batchdata --query "$MKT" --market "$MKT" --limit 320 >> "$LOG" 2>&1; then
      echo "$MKT" >> "$USED"; SOURCED=$((SOURCED+1))
    else
      log "source FAILED: $MKT (marking used to avoid retry loop)"; echo "$MKT" >> "$USED"
    fi
  done
  if [ "$SOURCED" -gt 0 ]; then
    log "dedup+score after sourcing $SOURCED market(s)"
    "$CLI" dedup >> "$LOG" 2>&1
    "$CLI" score >> "$LOG" 2>&1
  fi
fi

# Recompute cap immediately before pushing (safety against any drift)
P=$(pool); REMAIN=$(( CAP - P ))
if [ "$REMAIN" -le 0 ]; then log "cap reached pre-push (pool=$P)"; launchctl unload "$PLIST" 2>/dev/null; exit 0; fi
PUSH_N=$REMAIN; [ "$PUSH_N" -gt "$PER_RUN_MAX" ] && PUSH_N=$PER_RUN_MAX

log "pushing up to $PUSH_N net-new (pool=$P, cap=$CAP)"
"$CLI" push-tranchi --include-cold --skip-pushed --top "$PUSH_N" --batch-size 50 >> "$LOG" 2>&1
NP=$(pool)
log "=== run end: pool $P -> $NP (+$(( NP - P ))), remaining=$(( CAP - NP )) ==="
[ "$(( CAP - NP ))" -le 0 ] && { log "CAP reached — unloading cron."; launchctl unload "$PLIST" 2>/dev/null; }
exit 0
