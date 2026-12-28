/*
 * Check a Bluetooth codec file of PipeWire: load it like PipeWire does, and see
 * if it can receive (decode) each of the codecs we want from it. For LDAC, also
 * send a test tone through the encoder and the decoder, and compare.
 *
 * Usage: check-codec libspa-codec-bluez5-NAME.so CODEC...
 *
 * media-codecs.h is a private header of PipeWire, so this must be compiled
 * against the source that the codec file was built from.
 */

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <spa/param/audio/format-utils.h>
#include <spa/support/plugin.h>
#include <spa/utils/string.h>

#include "media-codecs.h"

#define RATE		48000
#define CHANNELS	2
#define SECONDS		2
#define FRAMES		(RATE * SECONDS)
#define PACKET_SIZE	679		/* what a phone sends at most per packet */
#define MAX_DELAY	1024		/* samples to try when lining up the two signals */
#define MIN_QUALITY_DB	100.0		/* 16-bit sound cannot be better than 98 dB */

#define fail(...) do { \
	fprintf(stderr, "ERROR: " __VA_ARGS__); \
	fputc('\n', stderr); \
	exit(1); \
} while (0)

static int32_t input[FRAMES][CHANNELS];
/* Some room behind the end: the decoder wants space for its largest block */
static int32_t output[FRAMES + 4096][CHANNELS];

static const struct media_codec * const *load_codecs(const char *file)
{
	const struct spa_handle_factory *factory;
	const struct spa_bluez5_codec_a2dp *plugin;
	spa_handle_factory_enum_func_t enum_func;
	struct spa_handle *handle;
	uint32_t index = 0;
	void *library, *iface;

	/* RTLD_NOW: also finds functions that are missing from its libraries */
	if ((library = dlopen(file, RTLD_NOW)) == NULL)
		fail("%s", dlerror());
	if ((enum_func = dlsym(library, SPA_HANDLE_FACTORY_ENUM_FUNC_NAME)) == NULL)
		fail("%s is not a PipeWire plugin", file);
	if (enum_func(&factory, &index) <= 0)
		fail("%s has nothing in it", file);

	handle = calloc(1, spa_handle_factory_get_size(factory, NULL));
	if (handle == NULL || spa_handle_factory_init(factory, handle, NULL, NULL, 0) < 0)
		fail("%s does not start", file);
	if (spa_handle_get_interface(handle, SPA_TYPE_INTERFACE_Bluez5CodecMedia, &iface) < 0)
		fail("%s has no Bluetooth codecs", file);

	plugin = iface;
	if (plugin->iface.version != SPA_VERSION_BLUEZ5_CODEC_MEDIA)
		fail("%s was built from another PipeWire version", file);
	return plugin->codecs;
}

/* How close the output is to the input, in dB, at the best delay */
static double measure_quality(size_t frames)
{
	double best = -1000.0;
	int delay;

	/* Leave out the start and the end, where the codec fades in and out */
	for (delay = 0; delay < MAX_DELAY; delay++) {
		double signal = 0.0, noise = 0.0;
		size_t i;
		int c;

		for (i = RATE / 4; i + MAX_DELAY < frames; i++) {
			for (c = 0; c < CHANNELS; c++) {
				double in = input[i][c];
				double diff = (double)output[i + delay][c] - in;
				signal += in * in;
				noise += diff * diff;
			}
		}
		best = fmax(best, 10.0 * log10(signal / fmax(noise, 1.0)));
	}
	return best;
}

static void check_ldac(const struct media_codec *codec)
{
	static const uint8_t wanted_rates = LDAC_SAMPLING_FREQ_44100 | LDAC_SAMPLING_FREQ_48000;
	struct media_codec_audio_info wanted = { .rate = RATE, .channels = CHANNELS };
	struct spa_audio_info info = {
		.media_type = SPA_MEDIA_TYPE_audio,
		.media_subtype = SPA_MEDIA_SUBTYPE_raw,
		.info.raw = { .format = SPA_AUDIO_FORMAT_S32, .rate = RATE, .channels = CHANNELS },
	};
	uint8_t caps[A2DP_MAX_CAPS_SIZE], config[A2DP_MAX_CAPS_SIZE], packet[4096];
	/* The highest quality, 990 kbit/s */
	const struct spa_dict_item item = SPA_DICT_ITEM_INIT("bluez5.a2dp.ldac.quality", "hq");
	const struct spa_dict settings = SPA_DICT_INIT(&item, 1);
	size_t consumed = 0, produced = 0, packets = 0, sent = 0;
	const size_t bytes = sizeof(input);
	int caps_size, config_size, block_size, i;
	void *sender, *receiver, *props;
	double quality;

	caps_size = codec->fill_caps(codec, MEDIA_CODEC_FLAG_SINK, NULL, caps);
	if (((a2dp_ldac_t *)caps)->frequency != wanted_rates)
		fail("ldac offers other sample rates than 44.1 and 48 kHz");
	config_size = codec->select_config(codec, 0, caps, caps_size, &wanted, NULL, config, NULL);
	if (config_size < 0)
		fail("ldac refuses its own settings");

	props = codec->init_props(codec, 0, &settings);
	sender = codec->init(codec, 0, config, config_size, &info, props, PACKET_SIZE);
	receiver = codec->init(codec, MEDIA_CODEC_FLAG_SINK, config, config_size, &info, NULL, PACKET_SIZE);
	if (sender == NULL || receiver == NULL)
		fail("ldac does not start");
	block_size = codec->get_block_size(sender);

	/* Another tone on each side, so that swapped sides are noticed */
	for (i = 0; i < FRAMES; i++) {
		input[i][0] = (int32_t)(0.5 * INT32_MAX * sin(2.0 * M_PI * 1000.0 * i / RATE));
		input[i][1] = (int32_t)(0.5 * INT32_MAX * sin(2.0 * M_PI * 440.0 * i / RATE));
	}

	while (consumed + block_size <= bytes) {
		int flush = NEED_FLUSH_NO, used, header;
		size_t size, written, out;

		size = codec->start_encode(sender, packet, sizeof(packet), packets, 0);
		while (flush == NEED_FLUSH_NO && consumed + block_size <= bytes) {
			used = codec->encode(sender, (uint8_t *)input + consumed, block_size,
					packet + size, sizeof(packet) - size, &written, &flush);
			if (used <= 0)
				fail("ldac does not encode");
			consumed += used;
			size += written;
		}
		if (flush == NEED_FLUSH_NO)
			break;

		header = codec->start_decode(receiver, packet, size, NULL, NULL);
		if (header <= 0)
			fail("ldac does not accept packet %zu", packets);
		used = codec->decode(receiver, packet + header, size - header,
				(uint8_t *)output + produced, sizeof(output) - produced, &out);
		if (used < 0 || (size_t)(header + used) != size)
			fail("ldac does not decode packet %zu", packets);
		produced += out;
		sent += size;
		packets++;
	}

	quality = measure_quality(produced / sizeof(output[0]));
	printf("  ldac: %zu packets, %.0f kbit/s, error %.1f dB below the tone\n", packets,
			sent * 8.0 / 1000.0 / (produced / sizeof(output[0]) / (double)RATE), quality);
	if (quality < MIN_QUALITY_DB)
		fail("ldac changes the sound too much");

	codec->deinit(sender);
	codec->deinit(receiver);
	codec->clear_props(props);
}

int main(int argc, char *argv[])
{
	const struct media_codec * const *codecs;
	int i, c;

	if (argc < 3)
		fail("usage: %s FILE CODEC...", argv[0]);
	codecs = load_codecs(argv[1]);

	for (i = 2; i < argc; i++) {
		for (c = 0; codecs[c] != NULL; c++)
			if (spa_streq(codecs[c]->name, argv[i]))
				break;
		if (codecs[c] == NULL)
			fail("%s has no codec %s", argv[1], argv[i]);
		if (codecs[c]->start_decode == NULL || codecs[c]->decode == NULL)
			fail("%s can only send, not receive", argv[i]);
		printf("%s: can receive\n", argv[i]);
		if (spa_streq(argv[i], "ldac"))
			check_ldac(codecs[c]);
	}
	return 0;
}
