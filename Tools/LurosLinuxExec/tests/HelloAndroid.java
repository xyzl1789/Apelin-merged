public class HelloAndroid {
    public static void main(String[] args) {
        System.out.println("HELLO_FROM_ANDROID_ART_DEX");
        System.out.println("os.arch=" + System.getProperty("os.arch")
            + " vm=" + System.getProperty("java.vm.name")
            + " ver=" + System.getProperty("java.vm.version"));

        long t0 = System.nanoTime();
        long sum = 0x123456789abcdef0L;
        for (int i = 1; i <= 5_000_000; i++) {
            sum = sum * 6364136223846793005L + i;
            sum ^= (sum >>> 17);
        }
        long elapsedMs = (System.nanoTime() - t0) / 1_000_000L;
        System.out.println("art_checksum=0x" + Long.toHexString(sum) + " elapsed_ms=" + elapsedMs);
    }
}
