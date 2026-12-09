// trace-uploader uploads gg2_trace's per-round traces (issue #113). It runs beside a game server and
// shares its spool directory:
//
//	<round>.jsonl.part   the round being recorded (left alone; finished here if it goes stale)
//	<round>.jsonl        a finished round: assembled, gzipped, uploaded, indexed, then deleted
//	<round>.indexed.json an upload whose trace_rounds row was not there yet (gg2_stats2 writes it with
//	                     the round's other rows); the index update is retried until it is
//	<round>.jsonl.bad    a spool that could not be read; kept for a person to look at
//	.upload-*.tmp        a round's gzipped document on its way to the bucket (left by a crash: removed)
//
// The object is v2/YYYY/MM/DD/<round>.trace.json.gz (the round's UTC start date) in a private bucket;
// insurgency-mapgen's ingest validates it and writes the Parquet copy beside it. This runs no mapgen
// code. See plugins/sourcemod/scripting/gg2_trace.md.
package main

import (
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type config struct {
	spool       string
	interval    time.Duration
	stalePart   time.Duration
	indexMaxAge time.Duration
	databaseURL string
	s3          S3
}

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func envDuration(name string, fallback time.Duration) time.Duration {
	if v := os.Getenv(name); v != "" {
		if d, err := time.ParseDuration(v); err == nil {
			return d
		}
		slog.Warn("bad duration, using the default", "var", name, "value", v, "default", fallback)
	}
	return fallback
}

// secret is the environment variable name, or else the file of that name in S3_CREDENTIALS_DIR (a
// mounted ObjectBucketClaim Secret has AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY files).
func secret(name string) (string, error) {
	if v := os.Getenv(name); v != "" {
		return v, nil
	}
	dir := os.Getenv("S3_CREDENTIALS_DIR")
	if dir == "" {
		return "", nil
	}
	data, err := os.ReadFile(filepath.Join(dir, name))
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	return strings.TrimSpace(string(data)), err
}

func loadConfig() (config, error) {
	accessKey, err := secret("AWS_ACCESS_KEY_ID")
	if err != nil {
		return config{}, err
	}
	secretKey, err := secret("AWS_SECRET_ACCESS_KEY")
	if err != nil {
		return config{}, err
	}
	c := config{
		spool:       env("TRACE_SPOOL_DIR", "/traces"),
		interval:    envDuration("TRACE_POLL_INTERVAL", 15*time.Second),
		stalePart:   envDuration("TRACE_STALE_PART", 30*time.Minute),
		indexMaxAge: envDuration("TRACE_INDEX_MAX_AGE", 7*24*time.Hour),
		databaseURL: os.Getenv("DATABASE_URL"),
		s3: S3{
			Endpoint:  os.Getenv("S3_ENDPOINT"),
			Bucket:    os.Getenv("S3_BUCKET"),
			Region:    env("S3_REGION", "us-east-1"),
			AccessKey: accessKey,
			SecretKey: secretKey,
			Client:    &http.Client{Timeout: 5 * time.Minute},
		},
	}
	var missing []string
	for name, v := range map[string]string{"DATABASE_URL": c.databaseURL, "S3_ENDPOINT": c.s3.Endpoint, "S3_BUCKET": c.s3.Bucket,
		"AWS_ACCESS_KEY_ID": c.s3.AccessKey, "AWS_SECRET_ACCESS_KEY": c.s3.SecretKey} {
		if v == "" {
			missing = append(missing, name)
		}
	}
	if len(missing) > 0 {
		sort.Strings(missing)
		return c, fmt.Errorf("missing environment: %s", strings.Join(missing, ", "))
	}
	return c, nil
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stderr, nil)))
	cfg, err := loadConfig()
	if err != nil {
		slog.Error("configuration", "err", err)
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	pool, err := pgxpool.New(ctx, cfg.databaseURL)
	if err != nil {
		slog.Error("database", "err", err)
		os.Exit(2)
	}
	defer pool.Close()
	u := &uploader{cfg: cfg, index: &pgIndex{pool: pool}, put: cfg.s3.Put}
	slog.Info("started", "spool", cfg.spool, "bucket", cfg.s3.Bucket)
	for {
		u.pass(ctx)
		select {
		case <-ctx.Done():
			return
		case <-time.After(cfg.interval):
		}
	}
}

// Index sets a round's trace_rounds upload columns; false when the row is not there yet.
type Index interface {
	SetUploaded(ctx context.Context, round, key string, size int64) (bool, error)
}

type pgIndex struct{ pool *pgxpool.Pool }

func (p *pgIndex) SetUploaded(ctx context.Context, round, key string, size int64) (bool, error) {
	tag, err := p.pool.Exec(ctx,
		`UPDATE trace_rounds SET json_key = $2, json_bytes = $3, uploaded_at = now() WHERE trace_round = $1`,
		round, key, size)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

type uploader struct {
	cfg   config
	index Index
	put   func(ctx context.Context, key string, body io.Reader, size int64, payloadSHA256, contentType, contentEncoding string) error
	now   func() time.Time
}

func (u *uploader) clock() time.Time {
	if u.now != nil {
		return u.now()
	}
	return time.Now()
}

// One pass over the spool: stale .part files are finished, finished rounds uploaded, pending index
// updates retried. Errors are logged and the file is left for the next pass.
func (u *uploader) pass(ctx context.Context) {
	entries, err := os.ReadDir(u.cfg.spool)
	if err != nil {
		slog.Error("reading the spool", "err", err)
		return
	}
	for _, e := range entries {
		if ctx.Err() != nil {
			return
		}
		name := e.Name()
		path := filepath.Join(u.cfg.spool, name)
		switch {
		case strings.HasPrefix(name, ".upload-") && strings.HasSuffix(name, ".tmp"):
			// Left by an upload that never finished (the process was stopped): this pass redoes it.
			_ = os.Remove(path)
		case strings.HasSuffix(name, ".jsonl.part"):
			info, err := e.Info()
			if err == nil && u.clock().Sub(info.ModTime()) > u.cfg.stalePart {
				// The server stopped mid-round: the round is closed at its last record.
				done := strings.TrimSuffix(path, ".part")
				if err := os.Rename(path, done); err != nil {
					slog.Error("finishing a stale round", "file", name, "err", err)
					continue
				}
				slog.Warn("finished a round the server left open", "file", name)
				u.upload(ctx, done)
			}
		case strings.HasSuffix(name, ".jsonl"):
			u.upload(ctx, path)
		case strings.HasSuffix(name, ".indexed.json"):
			u.retryIndex(ctx, path)
		}
	}
}

type pending struct {
	Round string    `json:"round"`
	Key   string    `json:"key"`
	Bytes int64     `json:"bytes"`
	Since time.Time `json:"since"`
}

func objectKey(round, startedAt string) (string, error) {
	t, err := time.Parse(time.RFC3339, startedAt)
	if err != nil {
		return "", fmt.Errorf("started_at %q: %w", startedAt, err)
	}
	t = t.UTC()
	return fmt.Sprintf("v2/%04d/%02d/%02d/%s.trace.json.gz", t.Year(), t.Month(), t.Day(), round), nil
}

// upload assembles a finished round, uploads it and indexes it. The document is never held in
// memory: it is written from the spool, gzipped, to a temporary file beside the spool (hashing it on
// the way for the request signature), and the upload streams that file.
func (u *uploader) upload(ctx context.Context, path string) {
	name := filepath.Base(path)
	f, err := os.Open(path)
	if err != nil {
		slog.Error("opening a round", "file", name, "err", err)
		return
	}
	defer f.Close()
	tr, err := Assemble(f)
	if errors.Is(err, ErrNoHumans) {
		slog.Info("discarding a round with no person in it", "file", name)
		f.Close()
		_ = os.Remove(path)
		return
	}
	var key string
	if err == nil {
		key, err = objectKey(tr.Round, tr.StartedAt)
	}
	if err != nil {
		slog.Error("unreadable round, kept as .bad", "file", name, "err", err)
		f.Close()
		_ = os.Rename(path, path+".bad")
		return
	}

	tmp, err := os.CreateTemp(u.cfg.spool, ".upload-*.tmp")
	if err != nil {
		slog.Error("creating the upload file", "file", name, "err", err)
		return
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()
	hash := sha256.New()
	gz, _ := gzip.NewWriterLevel(io.MultiWriter(tmp, hash), gzip.BestCompression)
	if err := tr.JSON(gz); err != nil {
		slog.Error("writing a round", "file", name, "err", err)
		return
	}
	if err := gz.Close(); err != nil {
		slog.Error("compressing a round", "file", name, "err", err)
		return
	}
	size, err := tmp.Seek(0, io.SeekCurrent)
	if err == nil {
		_, err = tmp.Seek(0, io.SeekStart)
	}
	if err != nil {
		slog.Error("rewinding the upload file", "file", name, "err", err)
		return
	}
	if err := u.put(ctx, key, tmp, size, hex.EncodeToString(hash.Sum(nil)), "application/json", "gzip"); err != nil {
		slog.Error("upload failed, will retry", "file", name, "err", err)
		return
	}
	f.Close()
	slog.Info("uploaded", "round", tr.Round, "key", key, "bytes", size, "humans", tr.Humans, "bots", tr.Bots, "cut_off", tr.CutOff)

	ok, err := u.index.SetUploaded(ctx, tr.Round, key, size)
	if err == nil && ok {
		_ = os.Remove(path)
		return
	}
	// The row comes with gg2_stats2's next flush (or after a database outage): keep what to set.
	p := pending{Round: tr.Round, Key: key, Bytes: size, Since: u.clock()}
	data, _ := json.Marshal(p)
	marker := strings.TrimSuffix(path, ".jsonl") + ".indexed.json"
	if werr := os.WriteFile(marker, data, 0o644); werr != nil {
		slog.Error("keeping the index update", "file", name, "err", werr)
		return
	}
	_ = os.Remove(path)
	if err != nil {
		slog.Warn("index update failed, will retry", "round", tr.Round, "err", err)
	}
}

func (u *uploader) retryIndex(ctx context.Context, path string) {
	data, err := os.ReadFile(path)
	var p pending
	if err == nil {
		err = json.Unmarshal(data, &p)
	}
	if err != nil {
		slog.Error("unreadable index marker, removed", "file", filepath.Base(path), "err", err)
		_ = os.Remove(path)
		return
	}
	ok, err := u.index.SetUploaded(ctx, p.Round, p.Key, p.Bytes)
	switch {
	case err != nil:
		slog.Warn("index update failed, will retry", "round", p.Round, "err", err)
	case ok:
		slog.Info("indexed", "round", p.Round, "key", p.Key)
		_ = os.Remove(path)
	case u.clock().Sub(p.Since) > u.cfg.indexMaxAge:
		// gg2_stats2 never wrote the round (it was not recording, or the round was lost): the object
		// stays in the bucket, unindexed.
		slog.Warn("no trace_rounds row ever came; giving up on indexing", "round", p.Round, "key", p.Key)
		_ = os.Remove(path)
	}
}
