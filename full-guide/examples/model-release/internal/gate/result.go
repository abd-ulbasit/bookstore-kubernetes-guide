// Package gate scores one model on a fixed question set and compares two
// scorings question by question.
package gate

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
)

// Questions is the question set: multiple choice and short answers.
type Questions struct {
	MC []struct {
		Q       string   `json:"q"`
		Choices []string `json:"choices"`
		Gold    int      `json:"gold"`
	} `json:"mc"`
	Gen []struct {
		Context string   `json:"context"`
		Q       string   `json:"q"`
		Answers []string `json:"answers"`
	} `json:"gen"`
}

// Result is what is kept of one question each. It is small on purpose: a shard
// hands it back in its termination message, which holds 4096 bytes, and the
// whole set then fits easily in a ConfigMap, which holds 1 MiB.
//
// MC has five characters a question: the chosen option, 1 if it was the right
// one, then the probability of the right one as three hex digits (0 to 4095). Gen has one character a
// question: 1 if the answer contains a right answer.
type Result struct {
	MC  string `json:"mc"`
	Gen string `json:"gen"`
}

const mcWidth = 5

// Merge puts the shards back in question order: shard i of n holds the
// questions i, i+n, i+2n and so on. A missing shard is an error, never a
// smaller sample.
func Merge(shards []string) (Result, error) {
	parts := make([]Result, len(shards))
	var total Result
	mc, gen := 0, 0
	for i, s := range shards {
		if err := json.Unmarshal([]byte(s), &parts[i]); err != nil {
			return total, fmt.Errorf("shard %d: %w", i, err)
		}
		mc += len(parts[i].MC) / mcWidth
		gen += len(parts[i].Gen)
	}
	var a, b strings.Builder
	n := len(shards)
	for q := range mc {
		p := parts[q%n].MC
		if (q/n+1)*mcWidth > len(p) {
			return total, fmt.Errorf("shard %d is short of multiple choice results", q%n)
		}
		a.WriteString(p[q/n*mcWidth : (q/n+1)*mcWidth])
	}
	for q := range gen {
		p := parts[q%n].Gen
		if q/n >= len(p) {
			return total, fmt.Errorf("shard %d is short of short answer results", q%n)
		}
		b.WriteByte(p[q/n])
	}
	return Result{MC: a.String(), Gen: b.String()}, nil
}

// question returns the chosen option, whether it was right, and the
// probability of the right one.
func (r Result) question(i int) (pick byte, hit bool, gold float64) {
	q := r.MC[i*mcWidth : (i+1)*mcWidth]
	v, _ := strconv.ParseUint(q[2:], 16, 16)
	return q[0], q[1] == '1', float64(v) / 4095
}

// MismatchExit is the scorer's exit code for a file that has another digest, and
// for nothing else. A file that cannot be read is an ordinary failure.
const MismatchExit = 3

// ErrMismatch is what CheckFile wraps when the digest is wrong.
var ErrMismatch = errors.New("sha256 mismatch")

// CheckFile fails unless the file has this SHA-256.
func CheckFile(path, want string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != want {
		return fmt.Errorf("%w: %s: sha256 is %s, the release names %s", ErrMismatch, path, got, want)
	}
	return nil
}

// Encode and Decode are the stored form of a result.
func (r Result) Encode() (string, error) {
	b, err := json.Marshal(r)
	return string(b), err
}

func Decode(s string) (Result, error) {
	var r Result
	err := json.Unmarshal([]byte(s), &r)
	return r, err
}
