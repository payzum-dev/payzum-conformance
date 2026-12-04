package com.payzum.conformance;

import com.payzum.Json;
import java.util.ArrayList;
import java.util.List;

/**
 * Reads a top-level JSON array.
 *
 * <p>The SDK's decoder returns an object by contract — a response body is one —
 * so the one control-plane endpoint that answers with an array is parsed here,
 * by wrapping it into an object and unwrapping the result. That keeps the SDK's
 * own parser the only JSON implementation in the runner.
 */
final class JsonArrayReader {

    private JsonArrayReader() {
    }

    static Object read(final String text) {
        final String trimmed = text.trim();

        if (!trimmed.startsWith("[")) {
            return Json.decode(trimmed);
        }

        return Json.decode("{\"rows\":" + trimmed + "}").get("rows");
    }

    static List<Object> rows(final String text) {
        final Object parsed = read(text);

        if (parsed instanceof List) {
            @SuppressWarnings("unchecked")
            final List<Object> rows = (List<Object>) parsed;
            return rows;
        }

        return new ArrayList<>();
    }
}
