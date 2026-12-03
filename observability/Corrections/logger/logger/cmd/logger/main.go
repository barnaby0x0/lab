package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"logger/internal/loadgen"
	"logger/internal/logstream"
	"logger/internal/platform"
	"logger/internal/server"
	"logger/internal/telemetry"
)

const (
	serviceName = "logger"
	bufferSize  = 100_000 // Tampon de 100k logs en mémoire
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "Erreur : %v\n", err)
		os.Exit(1)
	}
}

func run() error {
	// Annulé sur SIGINT/SIGTERM (arrêt des tâches ECS)
	sigCtx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	containerID := platform.ContainerID()

	stream := logstream.New(bufferSize, logstream.OutputBoth)
	gen := loadgen.New(stream)

	// Le flusher a son propre contexte : il doit s'arrêter en dernier pour
	// écrire les logs restants.
	streamCtx, stopStream := context.WithCancel(context.Background())
	streamDone := make(chan struct{})
	go func() {
		defer close(streamDone)
		stream.Run(streamCtx)
	}()

	shutdownMetrics, metricsHandler, err := telemetry.Init(sigCtx, serviceName, containerID, stream, gen)
	if err != nil {
		stopStream()
		<-streamDone
		return fmt.Errorf("init OTel : %w", err)
	}

	port := os.Getenv("PORT")
	if port == "" {
		port = "5000"
	}
	srv := server.New(":"+port, stream, gen, containerID, metricsHandler)

	errCh := make(chan error, 1)
	go func() {
		fmt.Fprintf(os.Stderr, "Server listening on port %s...\n", port)
		errCh <- srv.ListenAndServe()
	}()

	autoStartInfinite(gen)

	var runErr error
	select {
	case runErr = <-errCh: // le serveur a échoué
	case <-sigCtx.Done():
	}

	// Arrêt ordonné : serveur, générateurs, flusher de logs, puis métriques.
	sctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	_ = srv.Shutdown(sctx)
	gen.Stop()
	stopStream()
	<-streamDone

	if err := shutdownMetrics(sctx); err != nil && runErr == nil {
		runErr = err
	}
	return runErr
}

// autoStartInfinite lance un worker infini au démarrage si AUTOSTART_INFINITY
// est activé (utile quand on n'a pas accès à l'API de contrôle, p. ex. sur ECS).
// AUTOSTART_DELAY fixe le délai entre deux logs en secondes (défaut : 1).
func autoStartInfinite(gen *loadgen.Generator) {
	if ok, _ := strconv.ParseBool(os.Getenv("AUTOSTART_INFINITY")); !ok {
		return
	}

	delay := server.DefaultInfiniteDelay
	if v := os.Getenv("AUTOSTART_DELAY"); v != "" {
		if d, err := strconv.ParseFloat(v, 64); err == nil && d >= 0 {
			delay = time.Duration(d * float64(time.Second))
		} else {
			fmt.Fprintf(os.Stderr, "AUTOSTART_DELAY invalide (%q), délai par défaut utilisé\n", v)
		}
	}

	gen.Start(loadgen.Infinite, delay)
	fmt.Fprintf(os.Stderr, "Génération infinie démarrée (delay=%s)\n", delay)
}
