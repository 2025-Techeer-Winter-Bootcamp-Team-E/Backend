#!/bin/bash
# =============================================================================
# 벡터 검색 성능 벤치마크 — products.detail_spec_vector (pgvector / HNSW)
#
# 상품 스펙 임베딩(1536d) 벡터의 Top-5 유사도 검색(L2) latency를 측정하고,
# HNSW 인덱스 ON/OFF를 EXPLAIN (ANALYZE) 기반으로 비교한다.
# 쿼리 벡터는 DB에 이미 저장된 임베딩을 재사용하므로 외부 임베딩 API가 필요 없다.
#
# 사용법:
#   # 1) pgvector 포함 로컬 DB 기동 + 덤프 로드 (예시)
#   docker run -d --name bench-db -e POSTGRES_DB=backend -e POSTGRES_USER=postgres \
#     -e POSTGRES_PASSWORD=postgres -p 5433:5432 pgvector/pgvector:pg16
#   docker exec -i bench-db psql -U postgres -d backend < <덤프.sql>
#
#   # 2) 벤치 실행 (psql 표준 환경변수로 접속)
#   PGHOST=localhost PGPORT=5433 PGDATABASE=backend PGUSER=postgres PGPASSWORD=postgres \
#     bash scripts/bench_vector_search.sh
#
# 측정 예시 (로컬 pgvector:pg16, 임베딩 상품 1,790건):
#   HNSW ON : mean 0.39ms / p50 0.36 / p95 0.49 / p99 1.01
#   HNSW OFF: mean 4.62ms / p50 4.56 / p95 5.03 / p99 5.27
#   → HNSW 인덱스로 약 12배 단축 (91.6%)
# =============================================================================
set -uo pipefail

PSQL="psql -t -A"          # 접속은 PGHOST/PGPORT/PGDATABASE/PGUSER/PGPASSWORD 환경변수 사용
N="${BENCH_N:-60}"         # 샘플 벡터 개수(반복 횟수)

echo "=== HNSW 인덱스 존재 확인 ==="
$PSQL -c "SELECT indexname FROM pg_indexes WHERE tablename='products' AND indexname LIKE '%hnsw%';"

echo ""
echo "=== 샘플 상품 ${N}개 벡터 추출 ==="
ids=$($PSQL -c "SELECT id FROM products WHERE detail_spec_vector IS NOT NULL ORDER BY id LIMIT ${N};")
tmp=$(mktemp -d)
for id in $ids; do
  $PSQL -c "SELECT detail_spec_vector FROM products WHERE id=${id};" > "${tmp}/${id}.txt"
done
echo "추출 완료: $(ls "$tmp" | wc -l | tr -d ' ')개"

echo ""
echo "=== EXPLAIN: HNSW 인덱스 실제 사용 여부 (ON 모드) ==="
first=$(echo "$ids" | head -1)
vec=$(cat "${tmp}/${first}.txt")
printf "SET enable_seqscan=off;\nEXPLAIN SELECT id FROM products ORDER BY detail_spec_vector <-> '%s' LIMIT 5;\n" "$vec" \
  | psql 2>/dev/null | grep -iE 'hnsw|index|seq scan' | head -5

# 측정: $1=라벨 $2=SET 구문
measure() {
  local label="$1" setup="$2" out="${tmp}/times_${1}.txt"
  : > "$out"
  for id in $ids; do
    vec=$(cat "${tmp}/${id}.txt")
    t=$(printf "%s\nEXPLAIN (ANALYZE, TIMING ON) SELECT id FROM products ORDER BY detail_spec_vector <-> '%s' LIMIT 5;\n" "$setup" "$vec" \
        | psql 2>/dev/null | grep 'Execution Time' | grep -oE '[0-9.]+' | head -1)
    [ -n "$t" ] && echo "$t" >> "$out"
  done
  echo ""
  echo "=== [$label] latency (ms), n=$(wc -l < "$out" | tr -d ' ') ==="
  sort -n "$out" | awk '
    {a[NR]=$1; s+=$1}
    END{ n=NR;
      printf "  mean=%.2f  min=%.2f  p50=%.2f  p95=%.2f  p99=%.2f  max=%.2f\n",
        s/n, a[1], a[int(n*0.5)+(n*0.5==int(n*0.5)?0:1)],
        a[int(n*0.95)+(n*0.95==int(n*0.95)?0:1)],
        a[int(n*0.99)+(n*0.99==int(n*0.99)?0:1)], a[n]; }'
}

# warm-up
printf "SELECT id FROM products ORDER BY detail_spec_vector <-> '%s' LIMIT 5;\n" "$vec" | psql >/dev/null 2>&1

measure "HNSW_ON"  "SET enable_seqscan=off; SET enable_indexscan=on;"
measure "HNSW_OFF" "SET enable_indexscan=off; SET enable_bitmapscan=off; SET enable_seqscan=on;"

echo ""
echo "=== 개선 배수 ==="
on=$(sort -n "${tmp}/times_HNSW_ON.txt"  | awk '{s+=$1}END{print s/NR}')
off=$(sort -n "${tmp}/times_HNSW_OFF.txt" | awk '{s+=$1}END{print s/NR}')
awk -v on="$on" -v off="$off" 'BEGIN{
  printf "  ON mean=%.2fms  OFF mean=%.2fms  →  %.1f배 빠름 (%.1f%% 단축)\n",
    on, off, off/on, (1-on/off)*100 }'

rm -rf "$tmp"
