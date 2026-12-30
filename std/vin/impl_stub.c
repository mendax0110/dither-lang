int vin_impl_create(int flag, char* path, int* w, int* h) {
    (void)flag; (void)path;
    if (w) *w = 0;
    if (h) *h = 0;
    return 0;
}

char* vin_impl__read_pixels(int fbo, int* w, int* h) {
    (void)fbo;
    if (w) *w = 0;
    if (h) *h = 0;
    return 0;
}