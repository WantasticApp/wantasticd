| profile A | profile B | classes (A / B) | plan | P_est | direct | p50 ms | p95 ms | punch pkts/trial | wire UDP pkts/trial | fallback ok |
|---|---|---|---|---|---|---|---|---|---|---|
| eif:t=65 | home | eim/eif / eim/apdf | rung4 | 0.00 | 6/6 | 0 | 2 | 2 | 2 | 6/6 |
| pba1024 | home | edm-block / eim/apdf | birthday | 0.90 | 6/6 | 629 | 757 | 97 | 97 | 6/6 |
| sym21k | home | edm-wide / eim/apdf | relay | 0.00 | 0/6 | - | - | 42 | 42 | 6/6 |
| home | pba1024:poison | eim/apdf / edm-block | birthday | 0.90 | 0/6 | - | - | 237 | 237 | 6/6 |
| home | pba1024:poison | eim/apdf / edm-block | birthday | 0.90 | 5/6 | 602 | 698 | 122 | 122 | 6/6 |
