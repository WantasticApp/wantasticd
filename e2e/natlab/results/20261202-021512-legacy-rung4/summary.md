| profile A | profile B | classes (A / B) | plan | P_est | direct | p50 ms | p95 ms | punch pkts/trial | wire UDP pkts/trial | fallback ok |
|---|---|---|---|---|---|---|---|---|---|---|
| home | seq | eim/apdf / edm-seq | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | seq:noise=20 | eim/apdf / edm-seq* | rung4-ordered | 0.00 | 0/3 | - | - | 40 | 40 | 3/3 |
| home | pba256 | eim/apdf / edm-block | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | pba1024 | eim/apdf / edm-block | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | pba4032 | eim/apdf / edm-block | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | sym2k | eim/apdf / edm-block | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | sym64k | eim/apdf / edm-wide | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| home | home+pba1024 | eim/apdf / edm-block | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
| hairpin-on | x | eim/apdf / eim/apdf | rung4-ordered | 0.00 | 3/3 | 0 | 1 | 3 | 3 | 3/3 |
| hairpin-off | x | eim/apdf / eim/apdf | rung4-ordered | 0.00 | 0/3 | - | - | 82 | 82 | 3/3 |
| home | home:poison | eim/apdf / eim/apdf | rung4-ordered | 0.00 | 0/3 | - | - | 40 | 40 | 3/3 |
| home:poison | home:poison | eim/apdf / eim/apdf | rung4-ordered | 0.00 | 0/3 | - | - | 41 | 41 | 3/3 |
