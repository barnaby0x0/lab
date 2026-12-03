1. /log?count=infinity

Les valeurs infinity, infinite et inf sont acceptées, sans tenir compte de la casse.
Le worker tourne jusqu'à /reset ou à l'arrêt du process, et les logs s'affichent sous la forme [W-1] [42/∞] ....
Sans delay, le mode infini applique 1 s entre chaque log. Sans cela, il saturerait le buffer de 100k logs et ferait grimper logs_dropped. Tu peux le surcharger avec ?count=infinity&delay=0.1.
La réponse JSON renvoie "count": "infinity". Les changements sont dans loadgen.go et server.go.

2. Démarrage automatique

Au lancement, un worker infini démarre si la variable d'environnement AUTOSTART_INFINITY vaut true.
AUTOSTART_DELAY règle le délai entre deux logs en secondes (1 par défaut).
Je l'ai rendu opt-in plutôt qu'actif par défaut, pour éviter qu'un make run en local lance un flux de logs sans que tu l'aies demandé. Dans une task definition ECS, il suffit d'ajouter ces variables d'environnement. Si tu préfères qu'il soit toujours actif, il suffit de retirer le test sur AUTOSTART_INFINITY dans autoStartInfinite (main.go).
/reset arrête aussi ce worker, y compris celui du démarrage. Pour le relancer, il faut rappeler /log?count=infinity, ou redémarrer la tâche.



internal/loadgen/loadgen.go (le worker)

Nouvelle constante Infinite = -1, juste avant l'interface Emitter.
Dans worker(), la boucle for i := 1; i <= count; i++ devient for i := 1; infinite || i <= count; i++.
Le texte [i/count] devient [i/total], avec total = "∞" en mode infini.
Le délai entre deux logs s'applique aussi en mode infini : if delay > 0 && (infinite || i < count).

internal/server/server.go (l'endpoint /log)

Ajout de l'import strings.
Nouvelle constante DefaultInfiniteDelay (1 s) et nouvelle fonction IsInfinite(), juste avant accessLog. Elles reconnaissent infinity, infinite et inf.
Dans le handler log(), le parsing de count accepte infinity et le delay passe à 1 s s'il n'est pas fourni.
La réponse JSON renvoie "count": "infinity" dans ce cas.
La description de /log dans la réponse de / a été mise à jour.

cmd/logger/main.go (le démarrage automatique)

Ajout de l'import strconv.
Appel de autoStartInfinite(gen) dans run(), juste avant le select qui attend le signal d'arrêt ou une erreur du serveur.
Nouvelle fonction autoStartInfinite() en fin de fichier. Elle lit AUTOSTART_INFINITY et AUTOSTART_DELAY, puis lance gen.Start(loadgen.Infinite, delay).

Les autres fichiers (logstream, telemetry, Dockerfile, Makefile) n'ont pas été touchés.
