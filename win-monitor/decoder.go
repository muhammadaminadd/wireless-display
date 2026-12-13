package main

import (
	"bytes"
	"image"
	"image/jpeg"
)

type DecodedFrame struct {
	Width  int
	Height int
	BGRA   []byte // Top-down 32-bit BGRA pixels for Windows GDI DIB
}

// DecodeJPEGToBGRA decodes JPEG bytes directly into a top-down BGRA32 buffer
// suitable for SetDIBitsToDevice / StretchDIBits with biHeight = -Height.
func DecodeJPEGToBGRA(jpegBytes []byte, reuse []byte) (DecodedFrame, error) {
	img, err := jpeg.Decode(bytes.NewReader(jpegBytes))
	if err != nil {
		return DecodedFrame{}, err
	}

	bounds := img.Bounds()
	w := bounds.Dx()
	h := bounds.Dy()
	needed := w * h * 4
	if cap(reuse) < needed {
		reuse = make([]byte, needed)
	} else {
		reuse = reuse[:needed]
	}

	switch src := img.(type) {
	case *image.YCbCr:
		ycbcrToBGRA(src, reuse)
	case *image.RGBA:
		rgbaToBGRA(src, reuse)
	default:
		genericToBGRA(img, reuse)
	}

	return DecodedFrame{
		Width:  w,
		Height: h,
		BGRA:   reuse,
	}, nil
}

func ycbcrToBGRA(src *image.YCbCr, dst []byte) {
	b := src.Bounds()
	w := b.Dx()
	h := b.Dy()
	minX, minY := b.Min.X, b.Min.Y

	switch src.SubsampleRatio {
	case image.YCbCrSubsampleRatio420:
		for y := 0; y < h; y++ {
			yi := (y + minY - src.Rect.Min.Y) * src.YStride
			ci := ((y + minY - src.Rect.Min.Y) >> 1) * src.CStride
			di := y * w * 4
			for x := 0; x < w; x++ {
				yy := int32(src.Y[yi+x]) * 0x10101
				cb := int32(src.Cb[ci+(x>>1)]) - 128
				cr := int32(src.Cr[ci+(x>>1)]) - 128

				r := (yy + 91881*cr) >> 16
				g := (yy - 22554*cb - 46802*cr) >> 16
				bl := (yy + 116130*cb) >> 16

				dst[di] = clampByte(bl)
				dst[di+1] = clampByte(g)
				dst[di+2] = clampByte(r)
				dst[di+3] = 255
				di += 4
			}
		}
	case image.YCbCrSubsampleRatio422:
		for y := 0; y < h; y++ {
			yi := (y + minY - src.Rect.Min.Y) * src.YStride
			ci := (y + minY - src.Rect.Min.Y) * src.CStride
			di := y * w * 4
			for x := 0; x < w; x++ {
				yy := int32(src.Y[yi+x]) * 0x10101
				cb := int32(src.Cb[ci+(x>>1)]) - 128
				cr := int32(src.Cr[ci+(x>>1)]) - 128

				r := (yy + 91881*cr) >> 16
				g := (yy - 22554*cb - 46802*cr) >> 16
				bl := (yy + 116130*cb) >> 16

				dst[di] = clampByte(bl)
				dst[di+1] = clampByte(g)
				dst[di+2] = clampByte(r)
				dst[di+3] = 255
				di += 4
			}
		}
	case image.YCbCrSubsampleRatio444:
		for y := 0; y < h; y++ {
			yi := (y + minY - src.Rect.Min.Y) * src.YStride
			ci := (y + minY - src.Rect.Min.Y) * src.CStride
			di := y * w * 4
			for x := 0; x < w; x++ {
				yy := int32(src.Y[yi+x]) * 0x10101
				cb := int32(src.Cb[ci+x]) - 128
				cr := int32(src.Cr[ci+x]) - 128

				r := (yy + 91881*cr) >> 16
				g := (yy - 22554*cb - 46802*cr) >> 16
				bl := (yy + 116130*cb) >> 16

				dst[di] = clampByte(bl)
				dst[di+1] = clampByte(g)
				dst[di+2] = clampByte(r)
				dst[di+3] = 255
				di += 4
			}
		}
	default:
		for y := 0; y < h; y++ {
			di := y * w * 4
			for x := 0; x < w; x++ {
				yi := src.YOffset(minX+x, minY+y)
				ci := src.COffset(minX+x, minY+y)
				yy := int32(src.Y[yi]) * 0x10101
				cb := int32(src.Cb[ci]) - 128
				cr := int32(src.Cr[ci]) - 128

				r := (yy + 91881*cr) >> 16
				g := (yy - 22554*cb - 46802*cr) >> 16
				bl := (yy + 116130*cb) >> 16

				dst[di] = clampByte(bl)
				dst[di+1] = clampByte(g)
				dst[di+2] = clampByte(r)
				dst[di+3] = 255
				di += 4
			}
		}
	}
}

func rgbaToBGRA(src *image.RGBA, dst []byte) {
	b := src.Bounds()
	w := b.Dx()
	h := b.Dy()
	for y := 0; y < h; y++ {
		si := y * src.Stride
		di := y * w * 4
		for x := 0; x < w; x++ {
			dst[di] = src.Pix[si+2]
			dst[di+1] = src.Pix[si+1]
			dst[di+2] = src.Pix[si]
			dst[di+3] = 255
			si += 4
			di += 4
		}
	}
}

func genericToBGRA(img image.Image, dst []byte) {
	b := img.Bounds()
	w := b.Dx()
	h := b.Dy()
	for y := 0; y < h; y++ {
		di := y * w * 4
		for x := 0; x < w; x++ {
			r, g, bl, _ := img.At(b.Min.X+x, b.Min.Y+y).RGBA()
			dst[di] = byte(bl >> 8)
			dst[di+1] = byte(g >> 8)
			dst[di+2] = byte(r >> 8)
			dst[di+3] = 255
			di += 4
		}
	}
}

func clampByte(v int32) byte {
	if v < 0 {
		return 0
	}
	if v > 255 {
		return 255
	}
	return byte(v)
}
