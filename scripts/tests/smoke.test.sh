#!/usr/bin/env bash
# ============================================================================
# scripts/tests/smoke.test.sh
# Duman testi: temiz bir SQL Server 2025 CU8 konteynerinde depodaki GERCEK sema ve
# seed betiklerini (bootstrap.sh) calistirir ve sonucun kullanilabilir oldugunu
# dogrular. Sahte veri yok, sahte Ollama yok. Yaklasik 1 dakika surer.
#
# Onkosul: docker. Calistirma:
#   scripts/tests/smoke.test.sh
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

echo "SQL Server 2025 konteyneri baslatiliyor"
start_sql

echo "bootstrap.sh calisiyor (sema + seed)"
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1
check "bootstrap.sh cikis kodu" 0 "$?"

echo
echo "Sema"
for pair in "shop.product_category" "shop.product" "shop.customer" "shop.payment_method" "shop.device" \
            "shop.customer_device" "shop.[order]" "shop.order_line" "shop.product_view" \
            "graph.customer_node" "graph.product_node" "graph.device_node" "graph.payment_node" "graph.ip_node" \
            "graph.purchased" "graph.viewed" "graph.uses_device" "graph.uses_ip" "graph.pays_with" \
            "vector.product_embedding" "vector.query_log" "ops.provider_config" "ops.rest_call_log"; do
    check "tablo var: ${pair}" 1 "$(sqlq "SELECT CASE WHEN OBJECT_ID(N'${pair}', 'U') IS NOT NULL THEN 1 ELSE 0 END")"
done
check "VECTOR(1024) kolonu" 1024 "$(sqlq "SELECT vector_dimensions FROM sys.columns WHERE object_id = OBJECT_ID(N'vector.product_embedding') AND name = 'embedding_bge_1024'" 2>/dev/null || echo yok)"

echo
echo "Seed"
for t in shop.product_category shop.product shop.customer shop.payment_method shop.device shop.[order] shop.order_line \
         graph.customer_node graph.product_node graph.purchased vector.product_embedding; do
    n="$(sqlq "SELECT COUNT(*) FROM ${t}")"
    [[ "${n:-0}" -gt 0 ]] && ok "${t} dolu (${n})" || bad "${t} bos"
done
check "her urunun embedding satiri var (embedding henuz bos)" "$(sqlq "SELECT COUNT(*) FROM shop.product")" \
    "$(sqlq "SELECT COUNT(*) FROM vector.product_embedding")"

echo
echo "Bagimlilik butunlugu"
check "yetim siparis satiri yok" 0 "$(sqlq "SELECT COUNT(*) FROM shop.order_line ol WHERE NOT EXISTS (SELECT 1 FROM shop.[order] o WHERE o.order_id = ol.order_id)")"
check "urunsuz siparis satiri yok" 0 "$(sqlq "SELECT COUNT(*) FROM shop.order_line ol WHERE NOT EXISTS (SELECT 1 FROM shop.product p WHERE p.product_id = ol.product_id)")"
check "sunucu bellek tavani uygulandi (3072 MB)" 3072 "$(sqlq "SELECT CAST(value_in_use AS INT) FROM sys.configurations WHERE name = 'max server memory (MB)'")"
check "motor SQL Server 2025" 17 "$(sqlq "SELECT CAST(SERVERPROPERTY('ProductMajorVersion') AS INT)")"

summary
