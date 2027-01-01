package replay

import (
	"testing"
	"time"
)

func TestMedianDuration(t *testing.T) {
	for _, test := range []struct {
		samples []time.Duration
		want    time.Duration
	}{
		{[]time.Duration{100}, 100},
		{[]time.Duration{100, 200}, 150},
		{[]time.Duration{100, 200, 900}, 200},
		{[]time.Duration{100, 200, 400, 900}, 300},
	} {
		if got := medianDuration(test.samples); got != test.want {
			t.Errorf("medianDuration(%v) = %v, want %v", test.samples, got, test.want)
		}
	}
}
