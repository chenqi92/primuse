import Foundation
import PrimuseKit
import Testing

struct PodcastFeedDiscoveryTests {
    @Test func honorsDocumentBaseAndIgnoresExamplesInInactiveMarkup() throws {
        let page = try #require(URL(string: "https://pod.example.org/shows/item/"))
        let html = """
        <!-- <link rel="alternate" type="application/rss+xml" href="comment.xml"> -->
        <script>let hint = '<link rel="alternate" type="application/atom+xml" href="demo.xml">'</script>
        <style>p:after { content: '<link rel="alternate" type="application/rss+xml" href="style.xml">' }</style>
        <base href="../feeds/">
        <link title="A > B" rel="Alternate" type="application/rss+xml ; charset=utf-8" href="pier.xml?a=1&amp;b=2">
        <link rel="alternate" type="application/rss+xml" href="pier.xml?a=1&amp;b=2#page">
        <link rel=self type=application/atom+xml href=//news.example.org/ferry.xml>
        """
        #expect(PodcastFeedDiscovery.feedURLs(in: html, baseURL: page).map(\.absoluteString) ==
                ["https://pod.example.org/shows/feeds/pier.xml?a=1&b=2", "https://news.example.org/ferry.xml"])
    }

    @Test func nonFeedMetadataAndIncompleteTagsDoNotBecomeSubscriptions() throws {
        let page = try #require(URL(string: "https://pod.example.org/"))
        let html = """
        <link rel="alternate" type="text/html" href="index.html">
        <a type="application/rss+xml" href="book.xml">example</a>
        <link rel="stylesheet" type="application/atom+xml" href="theme.css">
        <link rel="alternate" type="application/rss+xml" href="truncated.xml"
        """
        #expect(PodcastFeedDiscovery.feedURLs(in: html, baseURL: page).isEmpty)
    }
}
