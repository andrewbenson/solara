extern void SolaraNativeBenchStart(void);

__attribute__((constructor)) static void start(void) {
    SolaraNativeBenchStart();
}
