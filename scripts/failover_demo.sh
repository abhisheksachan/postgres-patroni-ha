#!/bin/bash
echo "=== BEFORE: cluster state ==="
curl -s http://localhost:8000/patroni-status | python3 -c "
import sys, json
for n in json.load(sys.stdin):
    role = n.get('role', 'unreachable')
    print(f'  {n[\"node\"]:6} -> {role:8}')
"

echo ""
echo ">>> Killing pg-2 (the primary)..."
docker stop pg-2

echo ""
echo "Waiting for Patroni to detect failure and elect a new leader..."
for i in 1 2 3 4 5 6 7 8; do
  sleep 5
  STATUS=$(curl -s http://localhost:8000/patroni-status 2>/dev/null)
  if [ -n "$STATUS" ]; then
    SUMMARY=$(echo "$STATUS" | python3 -c "
import sys,json
nodes = json.load(sys.stdin)
parts = [f'{n[\"node\"]}={n.get(\"role\",\"?\")}'  for n in nodes]
print('  +' + str($i * 5) + 's: ' + ', '.join(parts))
" 2>/dev/null)
    echo "$SUMMARY"
    # Stop polling once a new leader appears
    if echo "$STATUS" | python3 -c "
import sys,json
nodes=json.load(sys.stdin)
leaders=[n for n in nodes if n.get('role')=='primary']
sys.exit(0 if leaders else 1)
" 2>/dev/null; then
      echo "  >>> New leader elected!"
      break
    fi
  else
    echo "  +$(($i * 5))s: app unreachable (reconnecting...)"
  fi
done

echo ""
echo "=== FINAL STATE ==="
curl -s http://localhost:8000/patroni-status | python3 -c "
import sys, json
for n in json.load(sys.stdin):
    role = n.get('role', 'unreachable')
    err = n.get('error', '')
    print(f'  {n[\"node\"]:6} -> {role:8}  {err}')
"
