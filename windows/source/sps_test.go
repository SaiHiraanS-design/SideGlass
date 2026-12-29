package main

import (
	"bytes"
	"os"
	"os/exec"
	"strings"
	"testing"
)

func fields(t *testing.T, h264 []byte) string {
	c := exec.Command("ffmpeg", "-hide_banner", "-f", "h264", "-i", "-", "-c", "copy", "-bsf:v", "trace_headers", "-f", "null", "-")
	c.Stdin = bytes.NewReader(h264)
	b, _ := c.CombinedOutput()
	var out []string
	for _, l := range strings.Split(string(b), "\n") {
		if strings.Contains(l, "alignment_zero") {
			continue // padding
		}
		if i := strings.Index(l, "] "); i > 0 && strings.Contains(l, " = ") {
			f := strings.Fields(l[i+2:])
			if len(f) > 2 {
				out = append(out, f[1]+"="+f[len(f)-1])
			}
		}
		if strings.Contains(l, "nvalid") || strings.Contains(l, "Slice Header") {
			out = append(out, l)
			break
		}
	}
	return strings.Join(out, "\n")
}

// Every other setting must survive, for streams with and without the optional part, and for odd sizes.
func TestPatch(t *testing.T) {
	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("needs ffmpeg")
	}
	for _, v := range [][]string{
		{"1920x1200", "high", "bt709"}, {"1920x1080", "baseline", "bt709"}, {"2560x1600", "main", "unknown"},
	} {
		f := t.TempDir() + "/x.h264"
		if b, err := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s="+v[0]+":r=60", "-frames:v", "3", "-pix_fmt", "yuv420p",
			"-c:v", "libx264", "-tune", "zerolatency", "-profile:v", v[1], "-colorspace", v[2], "-color_primaries", v[2], "-x264-params", "nal-hrd=vbr:vbv-maxrate=9000:vbv-bufsize=9000:ref=4", f).CombinedOutput(); err != nil {
			t.Fatal(string(b))
		}
		in, _ := os.ReadFile(f)
		out, codec := patchVideo(in)
		if codec == "" || bytes.Equal(in, out) {
			t.Fatal("not patched", codec)
		}
		again, _ := patchVideo(out)
		if !bytes.Equal(again, out) {
			t.Error("patching twice must change nothing")
		}
		a, b := fields(t, in), fields(t, out)
		ca, _, _ := strings.Cut(a, "bitstream_restriction_flag")
		cb, rest, ok := strings.Cut(b, "bitstream_restriction_flag")
		if !ok || ca != cb || len(ca) < 200 {
			t.Errorf("settings changed:\n%s\n---\n%s", a, b)
		}
		if !strings.Contains(rest, "max_num_reorder_frames=0") || !strings.Contains(rest, "max_dec_frame_buffering=4") {
			t.Errorf("promise missing: %s", rest)
		}
		_, ta, _ := strings.Cut(a, "max_dec_frame_buffering")
		_, tb, _ := strings.Cut(b, "max_dec_frame_buffering")
		ta, _, _ = strings.Cut(ta, "nal_unit_type=7") // ffmpeg prints the settings twice
		tb, _, _ = strings.Cut(tb, "nal_unit_type=7")
		if ta[strings.Index(ta, "\n"):] != tb[strings.Index(tb, "\n"):] {
			t.Errorf("picture settings changed\n%s\n--\n%s", ta, tb)
		}
	}
}

// An SPS with no optional part at all, as some encoders make.
func TestPatchPlain(t *testing.T) {
	w := &bitWriter{}
	w.u(0x67, 8)
	w.u(66, 8)
	w.u(0xC0, 8)
	w.u(40, 8)
	for _, v := range []uint32{0, 0, 2, 1} { // id, frame_num bits, order type 2, one reference
		w.ue(v)
	}
	w.bit(0)
	w.ue(119)
	w.ue(74)
	w.bit(1)
	w.bit(1)
	w.bit(0)
	w.bit(0) // no optional part
	w.bit(1)
	out, err := patchSPS(w.b)
	if err != nil {
		t.Fatal(err)
	}
	got := fields(t, append(append([]byte{0, 0, 0, 1}, out...), 0, 0, 0, 1, 9, 0x10))
	if !strings.Contains(got, "pic_width_in_mbs_minus1=119") || !strings.Contains(got, "max_num_reorder_frames=0") {
		t.Error(got)
	}
	if _, err := patchSPS([]byte{0x67, 100, 0, 40, 0xff}); err == nil {
		t.Error("a cut-off SPS must be refused")
	}
}
