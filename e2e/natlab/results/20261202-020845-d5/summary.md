| profile A | profile B | classes (A / B) | plan | P_est | direct | p50 ms | p95 ms | punch pkts/trial | wire UDP pkts/trial | fallback ok |
|---|---|---|---|---|---|---|---|---|---|---|
| pba256:q=256 | pba256:q=256 | edm-block / edm-block | doubleblock | 0.98 | 5/6 | 3786 | 3830 | 538 | 538 | 6/6 |
| pba256:q=512 | pba256:q=512 | edm-block / edm-block* | doubleblock | 0.82 | 4/6 | 5121 | 7279 | 730 | 730 | 6/6 |
| pba512:q=512 | pba512:q=512 | edm-block / edm-block | doubleblock | 0.84 | 2/6 | 9185 | 9185 | 1346 | 1346 | 6/6 |
| pba512:q=1024 | pba512:q=1024 | edm-block / edm-block | doubleblock | 0.85 | 3/6 | 9258 | 9985 | 1184 | 1184 | 6/6 |
| pba1024:q=1024 | pba1024:q=1024 | edm-block / edm-block | doubleblock | 0.61 | 4/6 | 14986 | 16644 | 1684 | 1684 | 6/6 |
| pba1024:q=2048 | pba1024:q=2048 | edm-block / edm-block | doubleblock | 0.62 | 4/6 | 10059 | 10162 | 1277 | 1277 | 6/6 |
| pba4032:q=4032 | pba4032:q=4032 | edm-block / edm-block | doubleblock | 0.06 | 0/6 | - | - | 2048 | 2048 | 6/6 |
| pba4032:q=8064 | pba4032:q=8064 | edm-block / edm-block | doubleblock | 0.06 | 0/6 | - | - | 2048 | 2048 | 6/6 |
| sym2k | sym2k | edm-block / edm-block | doubleblock | 0.27 | 0/6 | - | - | 2003 | 2003 | 6/6 |
| sym21k | sym21k | edm-wide / edm-wide | doubleblock | 0.00 | 0/6 | - | - | 2048 | 2048 | 6/6 |
| sym64k | sym64k | edm-wide / edm-wide | doubleblock | 0.00 | 0/6 | - | - | 2048 | 2048 | 6/6 |
