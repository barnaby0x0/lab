---
title: Observabilité — Alloy, Loki, MSK
aliases: [alloy edge, pipeline logs, alloy loki msk]
tags: [observabilité, alloy, loki, opentelemetry, ecs, msk, aws]
created: 2026-12-01
status: brouillon
---

# Observabilité — Alloy, Loki, MSK

Synthèse d'une discussion sur l'architecture de collecte de logs et métriques : application Go instrumentée OpenTelemetry, sidecar Alloy sur ECS, gateway centrale, Loki, et buffer MSK pour une cible de 2500+ comptes AWS.

> [!abstract] Résumé en 5 lignes
> - L'app envoie ses métriques OTLP à un **Alloy edge** local (`127.0.0.1:4318`) ; les logs passent par stdout (FireLens) ou des fichiers montés.
> - **Alloy** reçoit, traite (drop, parsing, labels, enrichissement) et relaie : c'est un « passe-plat qui cuisine ».
> - **Loki** indexe uniquement les **labels**, stocke les chunks sur un object store, et répond aux requêtes LogQL.
> - Les **labels se posent en amont** (Alloy), pas dans Loki.
> - À grande échelle : `edge → ingest gateway → MSK → processing gateway → Loki/Mimir`.

---

## 1. Configurer l'export OpenTelemetry (Go)

`otlpmetrichttp.New(ctx)` sans option lit sa config dans les variables `OTEL_EXPORTER_OTLP_*`.

```bash
# URL de base : le SDK ajoute /v1/metrics
export OTEL_EXPORTER_OTLP_ENDPOINT=http://alloy.example.internal:4318

# URL complète, utilisée telle quelle
export OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=http://alloy.example.internal:4318/v1/metrics

# optionnel
export OTEL_EXPORTER_OTLP_HEADERS="authorization=Bearer xxx"
export OTEL_EXPORTER_OTLP_TIMEOUT=10000
export OTEL_EXPORTER_OTLP_COMPRESSION=gzip
```

- Le schéma de l'URL décide du TLS : `http://` désactive TLS, `https://` l'active.
- Sans variable, la valeur par défaut est `https://localhost:4318` (d'où des erreurs d'export si rien n'écoute).
- Les options passées dans le code (`WithEndpointURL`, `WithEndpoint` + `WithInsecure`, `WithHeaders`) sont **prioritaires** sur les variables d'environnement.
- `WithEndpoint` attend `host:port` **sans schéma**.

> [!warning] Métriques ≠ logs
> Le code étudié exporte des **métriques**. Pour des logs OTLP, il faut un `LoggerProvider` avec `otlploghttp` (`OTEL_EXPORTER_OTLP_LOGS_ENDPOINT`, suffixe `/v1/logs`).

Côté Alloy, il faut un récepteur OTLP HTTP :

```alloy
otelcol.receiver.otlp "default" {
  http { endpoint = "0.0.0.0:4318" }
  output { metrics = [otelcol.exporter.prometheus.default.input] }
}
```

---

## 2. Ports : 4318 vs 3100

| Port | Appartient à | Rôle |
|---|---|---|
| **4318** | OTLP/HTTP (spec OpenTelemetry) | Défaut du récepteur OTLP d'Alloy et du Collector. 4317 = OTLP/gRPC |
| **3100** | **Loki** | API HTTP de Loki (push `/loki/api/v1/push`, requêtes) |

Rien n'interdit d'utiliser 3100 pour le récepteur OTLP d'Alloy, mais c'est déconseillé : confusion avec Loki, conflit possible sur le même hôte, et perte de la convention.

### Les trois usages de 3100 dans la config étudiée

1. **`loki.source.api "firelens"` sur `127.0.0.1:3100`** : Alloy se fait passer pour un Loki local. Le plugin Fluent Bit `loki` de FireLens pousse vers ce port (son défaut).
2. **`loki.write "gateway"` vers `logs.oby.internal:3100`** : port du listener VPC Lattice (vers l'ALB sur le port 80). Aucun lien avec le 3100 du sidecar.
3. **`otelcol.exporter.otlphttp "gateway"` vers le même listener** : l'ALB distingue logs et métriques par le **chemin** (`/loki/api/v1/push` vs `/v1/metrics`).

```mermaid
flowchart LR
  app[App Go] -- "OTLP/HTTP :4318" --> edge[Alloy edge<br/>sidecar]
  fl[FireLens / Fluent Bit] -- "push Loki :3100" --> edge
  files[(*.log montés)] --> edge
  edge -- "/v1/metrics" --> gw[Gateway]
  edge -- "/loki/api/v1/push" --> gw
```

---

## 3. Alloy : un « passe-plat » qui sait cuisiner

`loki.source.api` implémente la partie **écriture** de l'API Loki (`POST /loki/api/v1/push`) : tout client Loki (Promtail, Fluent Bit, un autre Alloy…) ne voit pas la différence. Il n'implémente **ni requêtes, ni stockage, ni index**.

Alloy parle plusieurs « dialectes » en entrée :

- **Loki** : `loki.source.api`, `loki.source.file`, `loki.source.syslog`
- **Prometheus** : `prometheus.receive_http` (remote_write), `prometheus.scrape`
- **OpenTelemetry** : `otelcol.receiver.otlp`, `otelcol.receiver.jaeger`

Ce qu'il fait au passage :

- **Filtre** : `stage.drop` (healthchecks, logs d'accès)
- **Extrait / restructure** : JSON, regex, timestamp, labels, structured metadata
- **Enrichit** : `resourcedetection "ecs"` ajoute les attributs de la tâche ECS
- **Regroupe** : `batch`
- **Traduit** : reçoit dans un format, réémet dans un autre

Il ne stocke rien (hors petit buffer et WAL).

> [!tip] Intérêt du découplage
> L'app parle à `127.0.0.1`. Adresse de destination, retries, filtrage et enrichissement sont gérés par Alloy : pour changer de backend, on modifie Alloy, pas l'application.

---

## 4. Loki : bien plus que du stockage

**Écriture**
- Réception sur `/loki/api/v1/push`, validation, limites (débit, taille de ligne, nombre de labels, logs trop anciens).
- *Distributor* : répartit les flux entre *ingesters* par hash des labels.
- *Ingester* : garde les logs récents en mémoire (+ WAL), les regroupe en **chunks** compressés, les écrit dans le stockage.

**Stockage**
- Chunks dans un **object store** (S3, GCS, Azure Blob, ou filesystem en mono-instance).
- **Seuls les labels sont indexés**, pas le contenu des lignes.
- *Compactor* : fusion des index et **rétention**.

**Lecture**
- LogQL : `{component="api", level="ERROR"} |= "timeout"`.
- *Query frontend* (découpage, cache) et *queriers* (lecture des chunks, filtrage du texte à la volée).
- Requêtes de métriques sur logs : `rate({level="ERROR"}[5m])`.

**Autres** : *ruler* (alertes et règles d'enregistrement), multi-tenancy (`X-Scope-OrgID`), réception OTLP native des logs (Loki ≥ 3.0, `/otlp`).

> [!note] Pas d'interface graphique
> Loki expose une API HTTP. C'est **Grafana** qui sert d'écran (Explore, dashboards, alertes).

Pipeline complet : `app → Alloy → Loki → Grafana`. Pour les métriques, Mimir ou Prometheus jouent le rôle de Loki (PromQL).

### Comment l'index fonctionne

L'index associe des **labels à des chunks**, pas des mots à des lignes. Un flux = une combinaison unique de labels.

1. **Index** : labels + plage de temps → chunks concernés
2. **Object store** : récupération de ces chunks
3. **Filtrage** : lecture des lignes pour retrouver celles qui correspondent

Métaphore : les labels sont les **étiquettes sur les rayons** d'une bibliothèque, pas un catalogue de chaque phrase.

> [!important] Cardinalité
> Chaque valeur distincte d'un label crée un flux et gonfle l'index. Garder peu de labels à faible cardinalité (`level`, `component`) et mettre les valeurs à forte cardinalité (`event_id`, `counter`) en **structured metadata** : stockées avec les lignes, filtrables à la requête, mais **non indexées**.

---

## 5. Où sont posés les labels ?

**Avant Loki, dans Alloy** (ou chez le client qui pousse). Loki ne calcule pas les labels à partir du contenu.

| Étape | Mécanisme |
|---|---|
| Collecte | `loki.source.file` ajoute `filename` ; les clients `loki.source.api` envoient leurs propres labels |
| Traitement | `stage.regex` extrait `level`/`component`, `stage.labels` les promeut ; `stage.structured_metadata` joint `event_id`/`counter` sans indexer |
| Envoi (optionnel) | `external_labels` de `loki.write` (ex. `env`, `cluster`) |

Côté Loki : validation et limites ; depuis la 3.x, ajout possible de `service_name` et `detected_level` ; conversion de certains attributs de ressource en labels pour l'OTLP natif.

À la requête, `| json`, `| regexp`, `| logfmt` créent des labels **temporaires** : non indexés, ne sélectionnent pas les flux, plus coûteux.

---

## 6. Pattern : Alloy edge en sidecar ECS

Le traitement se fait au plus près de l'application.

**Avantages**
- Enrichissement possible **uniquement en local** (métadonnées de tâche ECS)
- Réduction du volume en amont (`stage.drop`)
- Règles propres à chaque application (parsing, `custom_stages`)
- Découplage app / backend
- Isolation des pannes (un sidecar qui plante n'affecte que sa tâche)

**Points de vigilance**
- **Coût par tâche** (CPU/mémoire réservés par réplica)
- **Dérive de config** : N sidecars = N déploiements → template unique (`${custom_stages}`), versionné, déploiement par vagues
- **Perte à l'arrêt** : buffer et WAL sont dans le stockage éphémère de la tâche
- **Traitement lourd** (regex complexes) = CPU volé à l'app : garder l'edge léger
- **Pas de vue globale** : agrégation, échantillonnage global, routage multi-tenant → gateway

**Découpage habituel**
- **Edge** : parsing propre à l'app, drop, labels, enrichissement ECS, batching
- **Gateway** : limites, labels globaux (`env`), routage multi-backends, auth, éventuellement tail sampling

---

## 7. ECS : ordre de démarrage et d'arrêt

ECS utilise le même graphe `dependsOn` dans les deux sens : au démarrage, une dépendance doit avoir atteint sa condition ; **à l'arrêt, l'ordre est inversé** (l'app reçoit `SIGTERM` d'abord, le sidecar ensuite).

Conditions : `START`, `HEALTHY`, `COMPLETE`, `SUCCESS`.

Chaîne FireLens : `app → log-router (Fluent Bit) → grafana-alloy`.

```json
{
  "name": "grafana-alloy",
  "essential": false,
  "stopTimeout": 30,
  "healthCheck": {
    "command": ["CMD-SHELL", "bash -c 'exec 3<>/dev/tcp/127.0.0.1/4318' || exit 1"],
    "interval": 10, "timeout": 5, "retries": 3, "startPeriod": 20
  }
},
{
  "name": "log-router",
  "essential": false,
  "stopTimeout": 30,
  "dependsOn": [{ "containerName": "grafana-alloy", "condition": "HEALTHY" }]
},
{
  "name": "app",
  "essential": true,
  "stopTimeout": 30,
  "dependsOn": [
    { "containerName": "log-router",    "condition": "START" },
    { "containerName": "grafana-alloy", "condition": "HEALTHY" }
  ]
}
```

Ordre obtenu : démarrage `alloy → log-router → app`, arrêt `app → log-router → alloy`.

> [!warning] À vérifier
> - L'image Alloy n'embarque probablement pas `curl` : le healthcheck teste le port 4318 via `/dev/tcp` de bash (**vérifier que `bash` existe dans l'image**). Un healthcheck qui échoue en permanence empêche l'app de démarrer.
> - Avec `essential: false` et `HEALTHY`, un Alloy jamais sain au démarrage bloque l'app ; un crash en cours de vie n'arrête pas la tâche.
> - `stopTimeout` : max 120 s sur Fargate. Les timeouts s'enchaînent (pire cas ≈ 90 s avec 3×30 s) : à garder en tête pour `deregistration_delay`.
> - Pas de dépendances circulaires (refusées par ECS).

---

## 8. Applications inconnues : contrat pour les équipes

Sans maîtrise du shutdown des apps :

- **Logs stdout** : déjà dans le pipe FireLens, vidés par Fluent Bit puis Alloy. **Fichiers** (`/mnt/app-logs`) : lus en continu par Alloy. Aucune coopération de l'app nécessaire.
- **Métriques OTLP** : perte d'au plus un intervalle d'export si l'app n'appelle pas `Shutdown` (15 s SDK Go, 60 s dans d'autres). Réduire avec `OTEL_METRIC_EXPORT_INTERVAL=10000`. Pour des compteurs cumulatifs, la valeur suivante rattrape.
- **SIGKILL** si l'app dépasse son `stopTimeout` : rendre `stopTimeout` configurable par app.

### Logs : stdout/fichier plutôt que SDK OTel

| Pourquoi | Détail |
|---|---|
| Indépendant du langage et du cycle de vie | Livraison assurée par la plateforme |
| Aucune dépendance au pipeline | L'app ne connaît ni Alloy, ni Loki |
| Maturité | Le SDK de logs OTel est inégal ; le batch en mémoire est perdu sans `Shutdown` |
| Débogage | stdout reste visible en local |

Ce que ça demande : un **format convenu** (regex actuelle `timestamp - LEVEL - [event_id] [counter] (component) message`, ou mieux **JSON structuré**, ou `custom_stages` par équipe) et **un message par ligne** (sinon `stage.multiline` ou JSON pour les stack traces).

### Contrat recommandé

- **Logs** : stdout ou fichier monté, format convenu. Rien d'autre.
- **Métriques** : OTel vers `127.0.0.1:4318`, ou mieux un **`/metrics` Prometheus** scrapé par `prometheus.scrape` (pull : aucun problème de flush à l'arrêt).
- **Traces** : SDK nécessaire ; inclure le `trace_id` dans les lignes de log pour corréler.

---

## 9. Buffer MSK : `edge → … → gateway`

Pattern reconnu (edge, bus de messages, gateway).

**Apports** : buffer durable (le WAL du sidecar disparaît avec la tâche), lissage des pics (backpressure), rejeu, plusieurs consommateurs possibles.

**Coûts** : 2-3 brokers minimum sur plusieurs AZ en permanence, composant stateful (topics, partitions, rétention, consumer lag), l'edge reste le maillon faible tant que Kafka est injoignable (file mémoire éphémère), latence et sérialisation en plus.

### Points techniques

1. **Pas de `loki.write` vers Kafka** : convertir en OTel à l'edge (`otelcol.receiver.loki` → `otelcol.exporter.kafka`), puis revenir à Loki sur la gateway (`otelcol.receiver.kafka` → `otelcol.exporter.loki`).
2. **Conversion Loki → OTLP → Loki délicate** : déclarer quels attributs redeviennent des labels (hints `loki.attribute.labels` / `loki.resource.labels`), sinon perte du contrôle de cardinalité. À tester avec les vrais pipelines.
3. **Alternative** : l'edge pousse du JSON brut vers Kafka, la gateway utilise `loki.source.kafka` (on garde les stages Loki, on perd le côté OTel).
4. **Connectivité** : Kafka n'est pas du HTTP, le client doit joindre chaque broker → Lattice ne suffit pas pour ce segment.
5. **Authentification** : IAM MSK (port 9098) avec le rôle de la tâche, ou SASL/SCRAM.

Exemple edge / gateway :

```alloy
// edge
otelcol.receiver.loki "default" {
  output { logs = [otelcol.exporter.kafka.msk.input] }
}
otelcol.exporter.kafka "msk" {
  brokers          = ["b-1.xxx:9098"]
  protocol_version = "2.8.0"
  encoding         = "otlp_proto"
  logs    { topic = "obs.logs" }
  metrics { topic = "obs.metrics" }
  authentication { sasl { mechanism = "AWS_MSK_IAM" } tls {} }
}

// gateway
otelcol.receiver.kafka "in" {
  brokers = ["b-1.xxx:9098"]
  protocol_version = "2.8.0"
  logs    { topic = "obs.logs"    encoding = "otlp_proto" }
  metrics { topic = "obs.metrics" encoding = "otlp_proto" }
  output {
    logs    = [otelcol.exporter.loki.default.input]
    metrics = [otelcol.exporter.otlphttp.mimir.input]
  }
}
```

> [!tip] Quand MSK ?
> **Cohérent** si on ne peut pas perdre de logs lors d'une panne gateway/Loki, si le volume est significatif, ou si on veut rejeu et multi-consommateurs. **Probablement trop** si le but est seulement de survivre à un redéploiement de la gateway : réplicas multiples derrière l'ALB + `sending_queue` persistante sur l'edge suffisent.

---

## 10. Cible : 2500+ comptes, 1 à 10 apps par compte

Contexte : coût non contraignant, gros débit, logs critiques.

### Ne pas faire écrire les edges directement dans MSK

- Connectivité réseau (Transit Gateway, CIDR chevauchants) ou MSK multi-VPC (vérifier les quotas)
- Des dizaines de milliers de producteurs = beaucoup de connexions sur les brokers
- Droits IAM sur le cluster pour chaque rôle de tâche de chaque compte

### Topologie recommandée

```mermaid
flowchart LR
  app[App] --> edge[Alloy edge<br/>compte spoke]
  edge -- "HTTP Lattice/ALB" --> ing[Ingest gateway<br/>compte central, multi-AZ]
  ing -- "acks=all" --> msk[(MSK)]
  msk --> proc[Processing gateway<br/>consumers]
  proc --> loki[(Loki)]
  proc --> mimir[(Mimir)]
```

- **Ingest gateway** : n'acquitte l'edge qu'**après** l'écriture dans Kafka (`acks=all`). Seule elle parle à MSK.
- **Edge** : garde ses retries et sa `sending_queue` (at-least-once, doublons possibles).
- **Processing gateway** : consomme Kafka, règles globales, écrit vers les backends.

### Checklist

1. **Multi-tenancy** : 1 compte AWS = 1 tenant (`X-Scope-OrgID`), dérivé de l'identité authentifiée à l'ingest. **Ne pas faire confiance à l'edge.**
2. **Limites par tenant** : débit, taille de ligne, nombre de labels, rétention (`limits_config` + overrides).
3. **Quotas Lattice** : associations de VPC par service network (à faire relever tôt). Alternative : PrivateLink par compte vers un NLB devant l'ingest.
4. **Kafka** : 3 AZ, réplication 3, `min.insync.replicas=2`, producteur idempotent, rétention de plusieurs jours, topic DLQ, **alerte sur le consumer lag**.
5. **Loki** : mode distribué, S3, autoscaling des ingesters et distributors.
6. **Format** : normaliser une fois à l'ingest plutôt que convertir à chaque étage.
7. **Logs critiques** : filet de sécurité possible en doublant vers CloudWatch Logs (coûteux, à réserver à ces flux).
8. **Gouvernance de config** : template Alloy versionné, déploiement par vagues, test automatisé des `custom_stages` (un bloc invalide casse la collecte du sidecar).

---

## 11. Dimensionnement : 500 000 logs/s (hypothèse de départ)

> [!warning] Ordres de grandeur
> Le débit réel n'est pas estimé. Tous les chiffres ci-dessous sont à valider par **test de charge**.

| Taille moyenne/ligne | Débit entrant | Par jour (brut) |
|---|---|---|
| 200 o | ~100 Mo/s | ~8,6 To |
| 500 o | ~250 Mo/s | ~21 To |
| 1 Ko | ~500 Mo/s | ~43 To |

Hypothèse centrale : **~250 Mo/s**, marge 2x pour les pics.

### Kafka (MSK)
- **Compression** snappy/zstd : flux ramené à ~20-30 % → ~50-75 Mo/s écrits ; réplication 3 → ~3x en interne.
- **Brokers** : type `m7g.4xlarge` ou plus, 3 AZ, multiple de 3 (6 à 12). Goulot = réseau et disque. Comparer avec **MSK Express brokers**.
- **Partitions** : ~5-10 Mo/s par partition → **100 à 200 partitions** (le nombre ne se réduit pas).
- **Clé de partition** : attention aux tenants chauds ; clé composite (tenant + hash du flux) ou aléatoire (Loki n'exige pas d'ordre strict entre flux).
- **Rétention** : 3 jours ≈ 13-20 To avant réplication, ~40-60 To avec réplication 3 ; tiered storage pour plus long.

### Ingest gateway
- Stateless, scalable horizontalement derrière NLB/ALB ; départ : une dizaine à une vingtaine de tâches de 4 vCPU.
- Vérifier quotas et **coût par Go de Lattice** (~21 To/jour à 250 Mo/s) ; comparer avec PrivateLink + NLB.
- Backpressure : 429/503 → l'edge retente ; dimensionner sa file pour quelques minutes de panne.

### Processing gateway
- Consumer group, réplicas jusqu'au nombre de partitions, **autoscaling sur le consumer lag** avec un plancher pour rattraper un backlog.
- Traitement léger (l'essentiel est fait à l'edge).

### Loki
- **Mode distribué obligatoire**, S3 (chunks + index TSDB), plusieurs dizaines de distributors/ingesters (à valider).
- **Cardinalité = vrai risque** : 2500 comptes × 10 apps → dizaines de milliers à millions de flux. Labels : `level`, `component`, au plus un identifiant tenant/app ; le reste en structured metadata ; limites de flux actifs par tenant.
- **Alternative à étudier** : backends colonnes (ClickHouse, solution managée), souvent moins chers pour la recherche plein texte à ce volume.

### Plan d'action
1. **Mesurer** taille de ligne et débit sur 5-10 apps représentatives.
2. **Test de charge bout en bout** (ingest, MSK, consumers, Loki) à 2x le débit visé, avec l'app `logger` Go comme générateur.
3. **Valider tôt les quotas** : Lattice, MSK (connexions, partitions/broker), PrivateLink.
4. **Plan de repli** si le backend est indisponible longtemps (MSK absorbe plusieurs jours, avec alerte sur le consumer lag).

---

## Liens

- [[Alloy]] · [[Loki]] · [[OpenTelemetry]] · [[VPC Lattice]] · [[MSK]]

## Questions ouvertes

- [ ] Taille moyenne d'une ligne et répartition gros / petits comptes
- [ ] Format de log imposé aux équipes (regex actuelle vs JSON)
- [ ] Healthcheck Alloy : `bash` disponible dans l'image ?
- [ ] Quotas Lattice vs PrivateLink à 2500 comptes
- [ ] Loki vs backend colonnes pour la recherche plein texte
