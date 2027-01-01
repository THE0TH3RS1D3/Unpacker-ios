// MainAr.cpp is compiled with -Dmain=sevenzip_main
int sevenzip_main(int argc, char *argv[]);
extern "C" int run7z(int argc, char **argv) { return sevenzip_main(argc, argv); }
