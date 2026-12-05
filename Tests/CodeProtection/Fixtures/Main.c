/* 只用于链接裁剪回归，不执行这个程序。 */
__attribute__((noinline, visibility("hidden"))) int unused_code_protection_probe(void) {
    return 73;
}
__attribute__((noinline, visibility("default"))) int exported_code_protection_probe(void) {
    return 0;
}
int main(void) {
    return exported_code_protection_probe();
}
