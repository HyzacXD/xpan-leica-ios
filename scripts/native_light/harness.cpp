// Runs the real native_light kernel on the CPU.   harness in.ppm field.bin out.ppm
#include <cstdio>
#include "native_light.metal"
#pragma clang diagnostic ignored "-Wdouble-promotion"
using metal::Image;
int main(int, char** v) {
  int w, h; FILE* f = fopen(v[1], "rb"); if (!f || fscanf(f, "P6 %d %d 255", &w, &h) != 2) return 2; fgetc(f);
  Image in(w, h), out(w, h);
  for (auto& p : in.px) { unsigned char b[3]; if (fread(b, 1, 3, f) != 3) return 2; p = float4(b[0] / 255.f, b[1] / 255.f, b[2] / 255.f, 1); }
  fclose(f);
  NativeLightUniforms u; f = fopen(v[2], "rb"); if (!f || fread(&u, sizeof u, 1, f) != 1) return 2;
  std::vector<float2> field(size_t(u.fieldWidth) * u.fieldHeight); if (fread(field.data(), sizeof(float2), field.size(), f) != field.size()) return 2;
  fclose(f);
  for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) native_light(in, out, u, field.data(), uint2(x, y));
  f = fopen(v[3], "wb"); fprintf(f, "P6 %d %d 255\n", w, h);
  for (auto& p : out.px) for (float c : {p.x, p.y, p.z}) { if (!(c >= -1e-4f && c <= 1.0005f)) { fprintf(stderr, "out of range %f\n", c); return 3; } fputc(int(c * 255 + .5f), f); }
  fclose(f);
}
