# Analyse Green IT — SMB-111

> **Date de l'analyse** : 24 décembre 2026  
> **Périmètre** : trois hôtes Proxmox (`dell-optiplex-3000-micro`, `asus-x540la`, `pve`) et la Livebox 5.  
> **Nature** : estimation documentée à partir des relevés RAPL, des caractéristiques matérielles et des prix publics ; elle ne remplace pas une mesure continue au compteur (voir § 6).

## 1. Résumé

| Indicateur | Valeur retenue | Plage d'incertitude |
|---|---:|---:|
| PUE opérationnel estimé | **1,10** | 1,00 – 1,50 |
| Puissance moyenne du périmètre (murale) | **107,4 W** | 81,3 – 191,8 W |
| Énergie annuelle | **941 kWh/an** | 712 – 1 680 kWh/an |
| Coût annuel de l'électricité (7 h HC/j) | **121 € TTC/an** | 91 – 216 € TTC/an |
| Équivalent OVHcloud Public Cloud | **1 219 – 2 575 € TTC/an** | selon la gamme retenue |

**Conclusion** : le cluster consomme environ **0,94 MWh par an** pour un coût électrique de l'ordre de **121 € TTC par an**. L'équivalent cloud OVHcloud revient **10 à 21 fois plus cher** en dépense annuelle (1 219 à 2 575 € TTC/an). Cette comparaison est une comparaison d'exploitation : elle ne valorise ni le matériel acheté, ni la connexion Internet du domicile, ni le temps d'administration.

---

## 2. Périmètre et hypothèses

| Élément | Hypothèse retenue |
|---|---|
| Hôtes inclus | `dell-optiplex-3000-micro`, `asus-x540la`, `pve` |
| Équipement réseau inclus | Livebox 5 |
| Durée de fonctionnement | 24 h/24, 365 j/an, soit **8 760 h/an** |
| Tarif électricité | **0,10 €/kWh en heures creuses**, **0,14 €/kWh en heures pleines** (tarif fourni, supposé TTC) |
| Heures creuses | **23 h 30 – 06 h 30 = 7 h/j** retenu en base ; variante **8 h/j** testée |
| Tarif moyen pondéré (7 h HC / 17 h HP) | **0,1283 €/kWh** |
| Tarif moyen pondéré (8 h HC / 16 h HP) | **0,1267 €/kWh** |
| PUE de base | **1,10** (hypothèse : alimentations/adaptateurs, distribution et refroidissement passif, sans climatisation dédiée) |
| Hors périmètre | autres équipements du domicile, écran, switch éventuel, fabrication/cycle de vie du matériel, remplacement, abonnement Internet |

Le PUE est défini comme le rapport entre l'énergie totale de l'installation et l'énergie des équipements IT. La puissance IT des hôtes est estimée à l'entrée de la carte mère (côté continu) ; le PUE de **1,10** couvre les pertes de conversion des alimentations et le refroidissement/la ventilation. La Livebox 5 est déjà donnée par le constructeur à la prise : elle n'est donc pas multipliée par le PUE.

---

## 3. Inventaire et puissance estimée

Les valeurs RAPL sont des relevés instantanés effectués en décembre 2026 sur les trois hôtes. Elles ne mesurent pas toute la machine : `psys` couvre la plateforme Dell, tandis que le domaine `package` ne couvre que le processeur (et `dram` la mémoire pour l'ASUS). Le complément (carte mère, stockage, ventilateurs, alimentation) est donc estimé.

| Hôte | Matériel | Relevé RAPL | Puissance IT retenue | Plage IT | Puissance murale à PUE 1,10 |
|---|---|---|---:|---:|---:|
| `dell-optiplex-3000-micro` | Dell OptiPlex 3000 Micro ; Intel Core i3-12100T (4C/8T, 35 W TDP) ; 32 Go DDR4-3200 ; NVMe KIOXIA 256 Go | `psys` ≈ **41 W** ; `package` ≈ 17 W | **41 W** (le `psys` couvre déjà la plateforme) | 35 – 55 W | 45,1 W |
| `asus-x540la` | ASUS X540LA ; Intel Core i3-5005U (2C/4T, 15 W TDP) ; 8 Go DDR3-1600 ; SSD SanDisk 256 Go | `package` ≈ 4,4 W + `dram` ≈ 1,2 W = 5,6 W | **12 W** (complément plateforme/SSD ≈ 6,4 W) | 9 – 18 W | 13,2 W |
| `pve` | MSI B450 Gaming Pro Carbon AC ; AMD Ryzen 3 2200G (4C/4T, 65 W TDP) ; 16 Go DDR4-2133 ; NVMe 1 To + 2 HDD SATA 1 To | `package` ≈ 5,9 W | **38 W** (complément ≈ 32,1 W : RAM, carte mère, NVMe, 2 HDD, ventilation) | 30 – 50 W | 41,8 W |
| **Sous-total hôtes** | | | **91 W** | 74 – 123 W | **100,1 W** |
| Livebox 5 | Consommation constructeur avec connexion au réseau | **7,3 W** (valeur à la prise) | **7,3 W** | 7,3 W | 7,3 W (pas de PUE) |
| **Total périmètre** | | | | | **107,4 W** |

Les TDP constructeur (35 W, 15 W, 65 W) servent de contrôle de cohérence, pas de valeur de consommation : un TDP est une enveloppe thermique, pas une puissance moyenne réelle. Les plages basses et hautes absorbent l'incertitude liée à l'absence de mesure murale et à la variabilité de la charge.

---

## 4. Consommation et coût annuels

### 4.1 Formules

Pour chaque hôte, la puissance IT est multipliée par le PUE pour obtenir la puissance murale des hôtes. L'énergie annuelle vaut :

```text
E_hôtes (kWh/an)   = PUE × Σ P_IT,hôte (W) × 8 760 / 1 000
E_Livebox (kWh/an) = 7,3 × 8 760 / 1 000 = 63,95 kWh/an
E_totale (kWh/an)  = E_hôtes + E_Livebox
Coût (€/an)        = E_totale × [(h_HC × 0,10 + h_HP × 0,14) / 24]
```

### 4.2 Scénarios

| Scénario | P_IT hôtes | PUE | P_murale hôtes | P_totale avec Livebox | E_hôtes (avec PUE) | E_Livebox | **E_totale** |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Basse** | 74 W | 1,00 | 74,0 W | 81,3 W | 648,2 kWh | 64,0 kWh | **712,2 kWh/an** |
| **Centrale** | 91 W | 1,10 | 100,1 W | 107,4 W | 876,9 kWh | 64,0 kWh | **940,8 kWh/an** |
| **Haute** | 123 W | 1,50 | 184,5 W | 191,8 W | 1 616,2 kWh | 64,0 kWh | **1 680,2 kWh/an** |

| Scénario | Énergie HC (7 h/j) | Énergie HP (17 h/j) | Coût avec 7 h HC/j | Coût avec 8 h HC/j |
|---|---:|---:|---:|---:|
| Basse | 207,7 kWh | 504,5 kWh | **91,40 €/an** | 90,21 €/an |
| **Centrale** | **274,4 kWh** | **666,4 kWh** | **120,74 €/an** | **119,17 €/an** |
| Haute | 490,1 kWh | 1 190,1 kWh | **215,62 €/an** | 212,82 €/an |

La Livebox 5 représente **64 kWh/an**, soit **6,8 %** de l'énergie du scénario central et environ **8,21 €/an**. Le passage de 7 h à 8 h d'heures creuses ne modifie le coût central que de **1,57 €/an** (0,1283 → 0,1267 €/kWh), car le tarif de base reste proche.

### 4.3 Sensibilité au PUE (puissance IT centrale de 91 W)

| PUE | Énergie totale | Coût annuel (7 h HC/j) |
|---:|---:|---:|
| 1,00 | 861,1 kWh/an | 110,51 €/an |
| **1,10** | **940,8 kWh/an** | **120,74 €/an** |
| 1,50 | 1 259,7 kWh/an | 161,66 €/an |

---

## 5. Comparaison avec OVHcloud Public Cloud

### 5.1 Dimensionnement équivalent

Le cluster actuel comporte cinq VM K3s : trois masters (`2 vCPU / 5 Go / 30 Go`) et deux workers (`2 vCPU / 4 Go / 30 Go`), soit **10 vCPU, 23 Go de RAM et 150 Go de disque** au total.

Les prix ci-dessous proviennent du catalogue public OVHcloud consulté le **24 décembre 2026** (prix HT, TVA de 20 % indiquée par le catalogue ; base de 730 h/mois). Les offres `d2` sont facturées au mois, les offres `b3`/`c3` à l'heure.

| Flavor OVHcloud | vCPU | RAM | Stockage | Prix catalogue |
|---|---:|---:|---|---:|
| `d2-8` | 4 | 8 Go | 50 Go SSD | 20,60 € HT/mois |
| `d2-4` | 2 | 4 Go | 50 Go SSD | 11,44 € HT/mois |
| `b3-8` | 2 | 8 Go | stockage local basse latence (volume non précisé dans l'extrait) | 0,0512 € HT/h ≈ 37,38 € HT/mois |
| `c3-4` | 2 | 4 Go | stockage local basse latence (volume non précisé dans l'extrait) | 0,0457 € HT/h ≈ 33,36 € HT/mois |

### 5.2 Coût des scénarios équivalents

| Scénario OVHcloud | Composition | Coût HT/mois | Coût TTC/mois | **Coût TTC/an** | Rapport / électricité centrale (121 €) |
|---|---|---:|---:|---:|---:|
| Économique (mensuel) | 3 × `d2-8` + 2 × `d2-4` | 84,68 € | 101,62 € | **1 219,39 €** | **10,1 ×** |
| Mixte | 3 × `b3-8` + 2 × `d2-4` | 135,01 € | 162,01 € | **1 944,12 €** | **16,1 ×** |
| Généraliste | 3 × `b3-8` + 2 × `c3-4` | 178,85 € | 214,62 € | **2 575,44 €** | **21,3 ×** |

Précisions de lecture :

- `d2-8` est surdimensionné en CPU pour un master (4 vCPU au lieu de 2), mais c'est la plus petite offre `d2` facturée au mois disposant d'au moins 5 Go de RAM et de 50 Go de stockage inclus.
- Pour `b3-8` et `c3-4`, le catalogue public ne détaille pas le volume de stockage local ; un stockage bloc additionnel éventuel augmenterait encore le coût.
- Le comparatif porte sur les **coûts d'exploitation**. Le cloud inclut l'infrastructure, le refroidissement, la redondance et la maintenance ; le cluster domestique a un coût matériel initial et un temps d'administration qui ne sont pas comptés ici. À l'inverse, l'abonnement Internet et l'électricité des autres équipements du domicile sont exclus du périmètre.
- Le catalogue OVHcloud ne fournit pas de consommation en kWh ni de PUE par instance : la comparaison avec le cloud est donc **économique**, pas énergétique.

---

## 6. Limites et amélioration de la mesure

1. **Pas de mesure murale continue** : les relevés RAPL sont partiels et instantanés ; ils ne remplacent pas un wattmètre ou une PDU/IPMI.
2. **PUE non mesuré** : 1,10 est une hypothèse de laboratoire domestique sans climatisation dédiée ; la plage 1,00–1,50 couvre les cas extrêmes.
3. **Plage heures creuses à confirmer** : 23 h 30–06 h 30 (7 h) est une hypothèse ; la variante 8 h est fournie.
4. **Tarif à confirmer sur facture** : 0,10/0,14 €/kWh sont les valeurs fournies, supposées TTC.
5. **Empreinte carbone non traitée** : l'analyse est énergétique et économique ; elle n'inclut pas l'analyse de cycle de vie du matériel ni les émissions grises.

Pour transformer l'estimation en mesure, placer trois prises mesurantes (ou une PDU) pendant au moins deux semaines, relever la consommation des trois hôtes et de la Livebox, puis remplacer les puissances IT estimées par les moyennes mesurées. La méthode et les formules ci-dessus restent valables.

---

## 7. Sources

Consultées le **24 décembre 2026**, sauf mention contraire.

1. **Cahier des charges SMB-111 — Projet 2026/2027**, page 12, bonus « Analyse Green IT : PUE estimé, kWh/an, coût annuel, comparaison avec une offre cloud équivalente, conclusion chiffrée et sourcée » (document `SMB111- Projet - 2026 2027.pdf`).
2. **Inventaire et relevés RAPL locaux** (décembre 2026) : `dell-optiplex-3000-micro`, `asus-x540la`, `pve` ; Valeurs `powercap`/RAPL : `psys` ≈ 41 W, `package` ≈ 17 W (Dell) ; `package` ≈ 4,4 W + `dram` ≈ 1,2 W (ASUS) ; `package` ≈ 5,9 W (`pve`).
3. **Intel ARK — Core i3-12100T** (TDP 35 W) : <https://www.intel.com/content/www/us/en/products/sku/132221/intel-core-i312100t-processor-12m-cache-up-to-4-10-ghz/specifications.html>.
4. **Intel ARK — Core i3-5005U** (TDP 15 W) : <https://www.intel.com/content/www/us/en/products/sku/83213/intel-core-i35005u-processor-3m-cache-2-00-ghz/specifications.html>.
5. **AMD — Ryzen 3 2200G** (TDP 65 W) : <https://www.amd.com/en/support/downloads/drivers.html/processors/ryzen/ryzen-2000-series/amd-ryzen-3-2200g.html>.
6. **Orange — Livebox 5**, rubrique « Informations consommation » : « Consommation avec connexion au réseau : 7,3 W » : <https://boutique.orange.fr/vitrines/internet-wifi/livebox-5>.
7. **OVHcloud — Public Cloud, tarifs** : <https://www.ovhcloud.com/fr/public-cloud/prices/> et catalogue API `GET https://api.ovh.com/1.0/order/catalog/public/cloud?ovhSubsidiary=FR` (TVA 20 %, flavors `d2-4`, `d2-8`, `b3-8`, `c3-4`).
8. **Tarif électrique et plage heures creuses** : valeurs fournies par l'utilisateur pour le contrat du domicile ; à confirmer sur la facture et le planning Linky.
