"""
Applet: Sound Transit
Summary: Seattle light rail times
Description: Shows upcoming arrivals at up to 2 different stations in Sound Transit's Link light rail system in Seattle.
Author: Jon Janzen
"""

load("animation.star", "animation")
load("encoding/json.star", "json")
load("http.star", "http")
load("render.star", "render")
load("schema.star", "schema")
load("time.star", "time")

# Some TidByt APIs require strings, but we want to use `None` values.
# ref `none_str_to_none_val`
NONE_STR = "__NONE__"

# The original author lived in Capitol Hill at the time of writing:
STATION1_DEFAULT = "40_99603"  # Capitol Hill N
STATION2_DEFAULT = "40_99610"  # Capitol Hill S
SHOULD_SCROLL_DEFAULT = True

# The screen is two 15px station rows around a 2px divider, which is the only
# split of 32px that leaves both rows the same. Everything in a row keeps a
# 1px margin: the badge fills the other 13px, and the headsign and times sit
# level with its top and bottom.
ROW_MARGIN = 1
DIVIDER_HEIGHT = 2
DIVIDER_COLOR = "#444"

# The route's letter or number in its coloured circle. Digits and capitals in
# 6x10 are drawn 5px by 7px, both odd like the circle, so they centre exactly.
BADGE_DIAMETER = 13
BADGE_FONT = "6x10"
BADGE_GLYPH_WIDTH = 5
BADGE_GLYPH_HEIGHT = 7

# The name line and the arrival times share the space right of the badge.
TEXT_WIDTH = 64 - BADGE_DIAMETER - 3 * ROW_MARGIN  # margins: left, after the badge, right
LINE_HEIGHT = 5
TEXT_GAP = 3  # between the two lines, which makes them as tall as the badge
TIMES_FONT = "tom-thumb"  # CG-pixel-3x5-mono is as small, but its 8 is hard to read
TIMES_COLOR = "#B84"
MAX_TIMES = 4  # upcoming arrivals per direction; fewer are shown if they do not fit

# The name line takes turns between the station and the trains' destination.
# The station is dimmer and the destination carries a mark, so that a glance
# at either one says which it is.
NAME_FONT = "CG-pixel-4x5-mono"
ORIGIN_COLOR = "#999"
DESTINATION_MARK = ">"

# A name too long for the line waits, scrolls until its end is in view and
# waits again before the line changes over. The times never scroll.
SCROLL_FRAME_MS = 50
ROLL_FRAMES = LINE_HEIGHT + 1
MAX_FRAMES = 15000 // SCROLL_FRAME_MS  # Pixlet cuts an animation off at 15s

# (frames to wait at each end, pixels scrolled per frame), most relaxed first.
PACES = [(30, 1), (20, 1), (20, 2), (12, 2), (12, 3), (8, 4)]

# With scrolling off, names are cut to what fits and each is a still frame. A
# platform with two lines has four of them, which have to fit in Pixlet's 15s.
STATIC_NAME_CHARS = 9
STATIC_FRAME_MS = 3500

# Cache next arrival information for a minute:
CACHE_TIMETABLE_SECONDS = 60

OBA_URL = "https://api.pugetsound.onebusaway.org/api/where/"
SOUND_TRANSIT_AGENCY = "40"
LIGHT_RAIL_TYPE = 0  # GTFS route_type; Sounder is 2 and ST Express is 3

# Cache route information (which stops exist, etc) for one day:
CACHE_ROUTE_SECONDS = 60 * 60 * 24

def none_str_to_none_val(maybe_none_str):
    if maybe_none_str == NONE_STR:
        return None
    return maybe_none_str

def station_id(config, key, default):
    # A Typeahead stores its pick as JSON, {"display": ..., "value": ...}. A
    # bare stop ID is what the defaults are, and what older configs may hold.
    raw = config.get(key)
    if not raw:
        return default
    if raw.startswith("{"):
        raw = json.decode(raw).get("value", "")
    return none_str_to_none_val(raw) or None

def oba_get(path, config):
    # Returns the response's data block, or None when OneBusAway refuses.
    response = http.get(
        OBA_URL + path + ".json?key=" + get_api_token(config) + "&includePolylines=false",
        ttl_seconds = CACHE_ROUTE_SECONDS,
    )
    if response.status_code != 200 or not response.body():
        print("Could not access OBA for " + path + ". HTTP Status: " + str(response.status_code))
        return None
    return json.decode(response.body()).get("data")

def link_platforms(config):
    # Every Link platform as {stop ID: struct(name, code, towards)}, where
    # towards lists the termini its trains run to. OneBusAway cannot search
    # stops by name, so the picker filters this list instead.
    routes = oba_get("routes-for-agency/" + SOUND_TRANSIT_AGENCY, config)
    if routes == None:
        return {}

    platforms = {}
    for route in routes.get("list", []):
        if route.get("type") != LIGHT_RAIL_TYPE:
            continue
        data = oba_get("stops-for-route/" + route["id"], config)
        if data == None:
            continue
        stops = {stop["id"]: stop for stop in data["references"]["stops"]}
        for grouping in data["entry"].get("stopGroupings", []):
            for group in grouping.get("stopGroups", []):
                terminus = group["name"]["name"]
                for stop_id in group["stopIds"]:
                    stop = stops.get(stop_id)
                    if stop == None:
                        continue
                    if stop_id not in platforms:
                        platforms[stop_id] = struct(name = stop["name"], code = stop.get("code", ""), towards = [])
                    towards = platforms[stop_id].towards
                    if terminus != stop["name"] and terminus not in towards:
                        towards.append(terminus)
    return platforms

def search_stations(pattern, config):
    pattern = pattern.strip().lower()
    if not pattern:
        return []

    # Both platforms of a station share its name, so the label says where the
    # trains go. A terminus has two platforms serving the same direction; those
    # are told apart by platform code.
    labels = {}
    for stop_id, platform in link_platforms(config).items():
        if pattern not in platform.name.lower():
            continue
        label = platform.name
        if len(platform.towards) > 0:
            label += " to " + " / ".join(sorted(platform.towards))
        labels.setdefault(label, []).append((platform.code, stop_id))

    options = []
    for label in sorted(labels.keys()):
        matches = sorted(labels[label])
        for code, stop_id in matches:
            display = label if len(matches) == 1 else "%s (%s)" % (label, code)
            options.append(schema.Option(display = display, value = stop_id))
    return options

now = time.now().unix

def get_api_token(config):
    # "OBAKEY" API key seems to work, but only use this as fallback
    return config.get("oba_api_key") or "OBAKEY"

def get_stop_data(stop_id, config):
    rep = http.get(OBA_URL + "schedule-for-stop/" + stop_id + ".json?key=" + get_api_token(config), ttl_seconds = CACHE_TIMETABLE_SECONDS)
    if rep.status_code != 200:
        fail("Could not access OBA")
    rep = rep.body()
    data = json.decode(rep)["data"]

    routes = {route["id"]: route for route in data["references"]["routes"]}

    station = ""
    for stop in data["references"].get("stops", []):
        if stop["id"] == stop_id:
            station = stop["name"]

    result_data = []

    for route_schedule in data["entry"]["stopRouteSchedules"]:
        route = routes[route_schedule["routeId"]]

        for direction_schedule in route_schedule["stopRouteDirectionSchedules"]:
            next_stop_times = []
            for stop_time in direction_schedule["scheduleStopTimes"]:
                arrival_time_from_now = int((stop_time["arrivalTime"] / 1000 - now) / 60)

                if arrival_time_from_now < 0:
                    continue

                next_stop_times.append(str(arrival_time_from_now))

                if len(next_stop_times) >= MAX_TIMES:
                    break

            result_data.append(
                struct(
                    route = struct(
                        color = "#" + route["color"] if len(route["color"]) > 0 else "#000",
                        name = route["shortName"][0],
                    ),
                    station = station,
                    headsign = direction_schedule["tripHeadsign"],
                    times = next_stop_times,
                ),
            )

    return result_data

def route_badge(name, color):
    # A circle centres its child's box, not what is drawn in it, and a glyph
    # does not fill its box: there is an empty row above it and an empty
    # column to its right. So the glyph is placed by its drawn size instead.
    return render.Stack(children = [
        render.Circle(color = color, diameter = BADGE_DIAMETER),
        render.Padding(
            pad = ((BADGE_DIAMETER - BADGE_GLYPH_WIDTH) // 2, (BADGE_DIAMETER - BADGE_GLYPH_HEIGHT) // 2 - 1, 0, 0),
            child = render.Text(name, font = BADGE_FONT),
        ),
    ])

def drawn_width(text):
    # Every glyph ends in an empty column, which the last one does not need.
    return max(text.size()[0] - 1, 0)

def fit_times(times, width):
    # As many whole times as fit, so that none is cut off part-way.
    fitted = ""
    for t in times:
        longer = fitted + "," + t if fitted else t
        if drawn_width(render.Text(longer, font = TIMES_FONT)) > width:
            break
        fitted = longer
    return fitted

def mover(text, points, cycle):
    # Moves text through (frame, x, y) points inside a window one line high.
    # Two points on the same frame would leave nothing to interpolate, so the
    # later one wins.
    frames = {}
    for frame, x, y in points:
        frames[frame] = [animation.Translate(x, y)]
    return animation.Transformation(
        child = text,
        width = TEXT_WIDTH,
        height = LINE_HEIGHT,
        duration = cycle,
        keyframes = [
            animation.Keyframe(percentage = frame / cycle, transforms = frames[frame])
            for frame in sorted(frames.keys())
        ],
    )

def scroll_frames(over, speed):
    return (over + speed - 1) // speed

def pick_pace(origin_over, destination_over, rows):
    # Pixlet stops an animation at MAX_FRAMES, and a platform with two lines
    # plays the cycle once for each. So the cycle has a budget, and when long
    # names would overrun it the waits get shorter and the scrolling faster.
    # Returns the first pace that fits, or failing that the quickest.
    pace = None
    for hold, speed in PACES:
        origin_frames = 2 * hold + scroll_frames(origin_over, speed)
        destination_frames = 2 * hold + scroll_frames(destination_over, speed)
        pace = struct(hold = hold, speed = speed, origin_frames = origin_frames, destination_frames = destination_frames)
        if rows * (origin_frames + destination_frames + 2 * ROLL_FRAMES) <= MAX_FRAMES:
            break
    return pace

def name_line(origin, destination, pace):
    # The line above the times, taking turns between the station and where its
    # trains are going. Each waits, scrolls sideways if it is too long until
    # its end is in view, and waits again; then both roll up one line, the old
    # one out of the top and the new one in from below.
    #
    # A text's turn lasts as long as the longest text of its kind on screen
    # needs, so that every row rolls at the same moment.
    origin_over = max(drawn_width(origin) - TEXT_WIDTH, 0)
    destination_over = max(drawn_width(destination) - TEXT_WIDTH, 0)
    roll = ROLL_FRAMES  # one pixel a frame, and one line plus a gap to cover
    hold = pace.hold

    origin_out = pace.origin_frames + roll  # destination is in place
    destination_end = origin_out + pace.destination_frames
    cycle = destination_end + roll

    return render.Stack(children = [
        mover(origin, [
            (0, 0, 0),
            (hold, 0, 0),
            (hold + scroll_frames(origin_over, pace.speed), -origin_over, 0),
            (pace.origin_frames, -origin_over, 0),
            (origin_out, -origin_over, -roll),
            # Out of sight, so this jump back to the start is never seen.
            (origin_out + 1, 0, roll),
            (destination_end, 0, roll),
            (cycle, 0, 0),
        ], cycle),
        mover(destination, [
            (0, 0, roll),
            (pace.origin_frames, 0, roll),
            (origin_out, 0, 0),
            (origin_out + hold, 0, 0),
            (origin_out + hold + scroll_frames(destination_over, pace.speed), -destination_over, 0),
            (destination_end, -destination_over, 0),
            (cycle, -destination_over, -roll),
        ], cycle),
    ])

def station_row(stop, name, times):
    return render.Row(
        children = [
            render.Padding(
                child = route_badge(stop.route.name, stop.route.color),
                pad = ROW_MARGIN,
            ),
            render.Padding(
                child = render.Column(
                    children = [
                        name,
                        render.Box(width = 1, height = TEXT_GAP),
                        times,
                    ],
                ),
                pad = (0, ROW_MARGIN, 0, 0),
            ),
        ],
    )

def show_stops(stop_id1, stop_id2, scroll, config):
    stop1_data = get_stop_data(stop_id1, config) if stop_id1 != None else []
    stop2_data = get_stop_data(stop_id2, config) if stop_id2 != None else []

    # Each route at a station is an (origin, destination, times) set of texts.
    stations = []
    widest_origin = 0
    widest_destination = 0
    for stop_data in [stop1_data, stop2_data]:
        texts = []
        for stop in stop_data:
            origin = stop.station
            destination = DESTINATION_MARK + stop.headsign
            if not scroll:
                origin = origin[:STATIC_NAME_CHARS]
                destination = destination[:STATIC_NAME_CHARS]
            origin = render.Text(origin, font = NAME_FONT, color = ORIGIN_COLOR)
            destination = render.Text(destination, font = NAME_FONT)
            times = render.Text(fit_times(stop.times, TEXT_WIDTH), font = TIMES_FONT, color = TIMES_COLOR)
            widest_origin = max(widest_origin, drawn_width(origin))
            widest_destination = max(widest_destination, drawn_width(destination))
            texts.append((origin, destination, times))
        stations.append(texts)

    pace = pick_pace(
        max(widest_origin - TEXT_WIDTH, 0),
        max(widest_destination - TEXT_WIDTH, 0),
        max(len(stop1_data), len(stop2_data)),
    )

    sequences = []
    for stop_data, texts in zip([stop1_data, stop2_data], stations):
        rows = []
        for stop, (origin, destination, times) in zip(stop_data, texts):
            if scroll:
                rows.append(station_row(stop, name_line(origin, destination, pace), times))
            else:
                # Nothing moves, so the two take turns as still frames.
                rows.append(station_row(stop, origin, times))
                rows.append(station_row(stop, destination, times))
        sequences.append(rows)

    # A station with fewer routes repeats its own until the other is done.
    longest = max([len(rows) for rows in sequences])
    for rows in sequences:
        for i in range(longest - len(rows)):
            if len(rows) > 0:
                rows.append(rows[i])

    return render.Column(children = [
        render.Sequence(children = sequences[0]),
        render.Box(color = DIVIDER_COLOR, height = DIVIDER_HEIGHT),
        render.Sequence(children = sequences[1]),
    ])

def main(config):
    scroll_names = config.bool("scroll_names", SHOULD_SCROLL_DEFAULT)
    station1 = station_id(config, "station1", STATION1_DEFAULT)
    station2 = station_id(config, "station2", STATION2_DEFAULT)

    # Scrolling needs many frames at a short delay. Without it, and in widget
    # mode, each route at a station is one still frame shown for a while.
    scroll = scroll_names and not config.bool("$widget")

    return render.Root(
        child = show_stops(station1, station2, scroll, config),
        delay = SCROLL_FRAME_MS if scroll else STATIC_FRAME_MS,
    )

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Typeahead(
                id = "station1",
                name = "Top station",
                desc = "The first station to show",
                icon = "arrowUp",
                handler = search_stations,
            ),
            schema.Typeahead(
                id = "station2",
                name = "Bottom station",
                desc = "The second station to show",
                icon = "arrowDown",
                handler = search_stations,
            ),
            schema.Toggle(
                id = "scroll_names",
                name = "Scroll names",
                desc = "Scroll the stop names if they're too long to fit on screen",
                icon = "scissors",
                default = SHOULD_SCROLL_DEFAULT,
            ),
            schema.Text(
                id = "oba_api_key",
                name = "OBA API Key",
                desc = "An OBA API key to access the OBA API.",
                icon = "key",
                secret = True,
            ),
        ],
    )
