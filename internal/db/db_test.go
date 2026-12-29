package db

import (
	"encoding/json"
	"math"
	"testing"
)

func TestNormalizeNumbers(t *testing.T) {
	for _, c := range []struct {
		in   any
		want string
	}{
		{int64(5), `5`},
		{int64(9007199254740991), `9007199254740991`},
		{int64(9007199254740993), `"9007199254740993"`},
		{int64(-9007199254740993), `"-9007199254740993"`},
		{uint64(18446744073709551615), `"18446744073709551615"`},
		{[]any{int64(1), int64(2)}, `[1,2]`},
		{[]any{int64(9007199254740993)}, `"[9007199254740993]"`},
		{map[string]any{"id": "9007199254740993"}, `{"id":"9007199254740993"}`},
		{1.5, `1.5`},
		{float32(1.1), `1.1`},
		{math.NaN(), `"NaN"`},
		{math.Inf(1), `"Infinity"`},
		{math.Inf(-1), `"-Infinity"`},
		{float32(math.Inf(-1)), `"-Infinity"`},
	} {
		got, err := json.Marshal(Normalize(c.in))
		if err != nil || string(got) != c.want {
			t.Errorf("Normalize(%v) = %s (%v), want %s", c.in, got, err, c.want)
		}
	}
}
