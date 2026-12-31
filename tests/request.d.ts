// Streaming request bodies require duplex in the test runtime.
interface RequestInit {
  duplex?: "half";
}
