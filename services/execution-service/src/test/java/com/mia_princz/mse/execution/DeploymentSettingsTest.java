package com.mia_princz.mse.execution;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.io.Reader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Properties;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import org.junit.jupiter.api.Test;

/**
 * The settings around this service that its own tests can't reach: the reverse proxy in front of it and the Compose
 * file that starts it. Each is read as text, and the proxy's locations are matched in nginx's own order.
 */
class DeploymentSettingsTest {

	private static final Path ROOT = Path.of("../..");

	private static final Pattern LOCATION = Pattern.compile("location\\s+(=|~\\*|~|\\^~)?\\s*(\\S+)\\s*\\{([^}]*)}");

	private static final Pattern SERVER = Pattern.compile("(?m)^server\\s*\\{([^}]*)}");

	@Test
	void httpAndHttpsServeTheSameRoutesAndHeaders() throws IOException {
		String servers = withoutComments("web/nginx.conf");
		List<String> blocks = SERVER.matcher(servers).results().map((match) -> match.group(1)).toList();

		assertThat(blocks).hasSize(2).allSatisfy((block) -> assertThat(block).contains("include /etc/nginx/app.conf;"));
		assertThat(blocks.get(0)).contains("listen 8080;");
		assertThat(blocks.get(1)).contains("listen 8443 ssl;", "http2 on;", "ssl_protocols TLSv1.2 TLSv1.3;");
		// Routes and headers live only in the shared file, so the two servers cannot drift apart.
		assertThat(servers).doesNotContain("location", "add_header");
		assertThat(Files.readAllLines(ROOT.resolve("web/Dockerfile")))
			.contains("COPY nginx-app.conf /etc/nginx/app.conf");
	}

	@Test
	void everyRouteKeepsTheSecurityHeadersAndNoneSendsHsts() throws IOException {
		// A location with an add_header of its own would lose every header set outside it.
		assertThat(proxy().locations())
			.allSatisfy((location) -> assertThat(location.directives()).as(location.pattern())
				.doesNotContainKey("add_header"));
		// This service's security filter sends HSTS on every request it sees as HTTPS.
		assertThat(withoutComments("web/nginx-app.conf")).contains("proxy_hide_header Strict-Transport-Security;")
			.doesNotContainIgnoringCase("add_header Strict-Transport-Security");
	}

	@Test
	void theProxyWaitsLongerForOperatorCommandsThanTheCloseDoes() throws IOException {
		Duration close = Duration.parse("PT" + applicationProperties().getProperty("mse.market.close-timeout"));

		for (String path : List.of("/api/v1/admin/market/close", "/api/v1/admin/bot-runs", "/api/v1/admin")) {
			Location location = proxy().route(path);

			assertThat(location.directive("proxy_pass")).as(path).contains("http://execution");
			// Waits before the close starts, such as for a database connection, still end in the service's answer.
			assertThat(readTimeout(location)).as(path).isGreaterThanOrEqualTo(close.plusSeconds(20));
		}
	}

	@Test
	void otherRoutesKeepTheProxysDefaultWait() throws IOException {
		for (String path : List.of("/api/v1/orders", "/api/v1/auth/login", "/api/v1/me", "/api/v1/market",
				"/api/v1/instruments")) {
			assertThat(proxy().route(path).directive("proxy_read_timeout")).as(path).isEmpty();
		}
		assertThat(proxy().route("/api/v1/administrators").directive("proxy_pass")).as("not an admin route").isEmpty();
	}

	@Test
	void streamsStayOpenAndUnbufferedForAnHour() throws IOException {
		for (String path : List.of("/api/v1/market-events", "/api/v1/account-events")) {
			Location location = proxy().route(path);

			assertThat(location.directive("proxy_buffering")).as(path).contains("off");
			assertThat(readTimeout(location)).as(path).isEqualTo(Duration.ofHours(1));
		}
	}

	@Test
	void composeAndTheEnvironmentTemplateKeepTheUsualCookieName() throws IOException {
		assertThat(applicationProperties().getProperty("server.servlet.session.cookie.name"))
			.isEqualTo("${MSE_SESSION_COOKIE:SESSION}");
		assertThat(composeService("execution-service"))
			.contains("      MSE_SESSION_COOKIE: ${MSE_SESSION_COOKIE:-SESSION}");
		assertThat(Files.readAllLines(ROOT.resolve(".env.example"))).contains("MSE_SESSION_COOKIE=SESSION");
	}

	private static Properties applicationProperties() throws IOException {
		Properties properties = new Properties();
		try (Reader reader = Files.newBufferedReader(Path.of("src/main/resources/application.properties"))) {
			properties.load(reader);
		}
		return properties;
	}

	private static List<String> composeService(String name) throws IOException {
		List<String> lines = Files.readAllLines(ROOT.resolve("compose.yaml"));
		int start = lines.indexOf("  " + name + ":");
		assertThat(start).as(name + " in compose.yaml").isNotNegative();
		int end = start + 1;
		while (end < lines.size() && (lines.get(end).isBlank() || lines.get(end).startsWith("   "))) {
			end++;
		}
		return lines.subList(start, end);
	}

	/** nginx's value, or its default of 60 s when the location sets none. */
	private static Duration readTimeout(Location location) {
		String value = location.directive("proxy_read_timeout").orElse("60s");
		Matcher matcher = Pattern.compile("(\\d+)(ms|s|m|h)").matcher(value);
		assertThat(matcher.matches()).as(value).isTrue();
		long amount = Long.parseLong(matcher.group(1));
		return switch (matcher.group(2)) {
			case "ms" -> Duration.ofMillis(amount);
			case "s" -> Duration.ofSeconds(amount);
			case "m" -> Duration.ofMinutes(amount);
			default -> Duration.ofHours(amount);
		};
	}

	private static Proxy proxy() throws IOException {
		String config = withoutComments("web/nginx-app.conf");
		List<Location> locations = new ArrayList<>();
		Matcher matcher = LOCATION.matcher(config);
		while (matcher.find()) {
			Map<String, String> directives = new LinkedHashMap<>();
			for (String statement : matcher.group(3).split(";")) {
				String[] parts = statement.strip().split("\\s+", 2);
				if (parts.length == 2) {
					directives.put(parts[0], parts[1]);
				}
			}
			locations.add(new Location(matcher.group(1) == null ? "" : matcher.group(1), matcher.group(2), directives));
		}
		return new Proxy(locations);
	}

	private static String withoutComments(String file) throws IOException {
		return Files.readString(ROOT.resolve(file)).replaceAll("(?m)#.*$", "");
	}

	private record Location(String modifier, String pattern, Map<String, String> directives) {

		Optional<String> directive(String name) {
			return Optional.ofNullable(directives.get(name));
		}

	}

	private record Proxy(List<Location> locations) {

		/**
		 * nginx's order: an exact match; else the longest prefix, unless a regular expression matches first, tried in
		 * the order written.
		 */
		Location route(String path) {
			Optional<Location> exact = locations.stream()
				.filter((location) -> location.modifier().equals("=") && location.pattern().equals(path))
				.findFirst();
			if (exact.isPresent()) {
				return exact.get();
			}
			Optional<Location> prefix = locations.stream()
				.filter((location) -> (location.modifier().isEmpty() || location.modifier().equals("^~"))
						&& path.startsWith(location.pattern()))
				.max(Comparator.comparingInt((location) -> location.pattern().length()));
			if (prefix.isPresent() && prefix.get().modifier().equals("^~")) {
				return prefix.get();
			}
			return locations.stream()
				.filter((location) -> location.modifier().startsWith("~"))
				.filter((location) -> Pattern
					.compile(location.pattern(), location.modifier().equals("~*") ? Pattern.CASE_INSENSITIVE : 0)
					.matcher(path)
					.find())
				.findFirst()
				.or(() -> prefix)
				.orElseThrow(() -> new AssertionError("no location for " + path));
		}

	}

}
