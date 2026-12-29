/* Offline policy selection using synthetic CoreFoundation accessors.
 * Compile the production parser directly so private store helpers stay private. */
#include "../userspace/nw_supplicant_frontend.c"
#include <assert.h>

static char root, order, first, second, boolean_false, boolean_true, one, zero;
static int with_second, count, second_first;
static const void *disabled;
static const char *security;

static unsigned long type_id(const void *p)
{
  if (p == &root || p == &first || p == &second) return 1;
  if (p == &order) return 2;
  if (p == &one || p == &zero) return 4;
  if (p == &boolean_true || p == &boolean_false) return 5;
  return 3;
}
static unsigned long dict_type(void) { return 1; }
static unsigned long array_type(void) { return 2; }
static unsigned long string_type(void) { return 3; }
static unsigned long number_type(void) { return 4; }
static void *make_string(const void *a, const char *x, unsigned enc) { return (void *)x; }
static unsigned char get_string(const void *x, char *d, long z, unsigned enc)
{
  return os_strlcpy(d, x, z) < (size_t)z;
}
static unsigned char get_number(const void *n, long k, void *p)
{
  assert(k == 9);
  *(int *)p = n == &one;
  return 1;
}
static long array_count(const void *p) { return count; }
static const void *array_get(const void *p, long i) { return (!!i ^ second_first) ? "second" : "first"; }
static void release_value(const void *p) {}
static const void *get_field(const void *p, const void *key)
{
  if (p == &root) {
    if (!strcmp(key, KNOWN_PREFIX "first")) return &first;
    if (!strcmp(key, KNOWN_PREFIX "second") && with_second) return &second;
    return NULL;
  }
  if (!strcmp(key, "AutoJoinDisabled")) return p == &first ? disabled : NULL;
  if (!strcmp(key, "SupportedSecurityTypes")) return security;
  return NULL;
}
static void apply(const void *p, void (*fn)(const void *, const void *, void *), void *ctx)
{
  fn(KNOWN_PREFIX "first", &first, ctx);
  if (with_second) fn(KNOWN_PREFIX "second", &second, ctx);
}
static struct store fake = {
  .dictionary_get = get_field, .dictionary_apply = apply, .type_id = type_id,
  .dictionary_type = dict_type, .array_type = array_type, .string_type = string_type,
  .number_type = number_type, .number_get = get_number, .array_count = array_count,
  .array_get = array_get, .string_get_c_string = get_string, .string_create = make_string,
  .release = release_value, .kcf_boolean_true = &boolean_true, .kcf_boolean_false = &boolean_false
};
static void check_choice(const void *ord, const char *expected, int passwordless, int owe)
{
  struct policy_choice choice = {0};
  int rc = choose_saved(&fake, ord, &root, &choice);
  if (!expected) {
    assert(rc && choice.issue && !strcmp(choice.issue,
        ord && ord != &order ? "invalid_order" : choice.eligible > 1 ? "ambiguous" : "no_candidate"));
    return;
  }
  assert(!rc && !strcmp(choice.ssid, expected));
  assert(choice.passwordless == passwordless && choice.owe_only == owe);
}
int main(int argc, char **argv)
{
  security = "WPA2 Personal";
  if (argc == 5) {
    /* The boot fixture decodes the actual XML and binary plist layouts. */
    count = strlen(argv[1]);
    second_first = *argv[1] == '2';
    with_second = atoi(argv[2]);
    disabled = atoi(argv[3]) ? &boolean_true : NULL;
    check_choice(&order, *argv[4] ? argv[4] : NULL, 0, 0);
    return 0;
  }
  assert(argc == 1);
  check_choice(&order, "first", 0, 0);
  check_choice(NULL, "first", 0, 0);
  with_second = 1;
  check_choice(&order, NULL, 0, 0);
  count = 2;
  check_choice(&order, "first", 0, 0);
  disabled = &boolean_true;
  check_choice(&order, "second", 0, 0);
  count = 0;
  check_choice(&order, "second", 0, 0);
  disabled = &one;
  check_choice(&order, "second", 0, 0);
  disabled = &zero;
  check_choice(&order, NULL, 0, 0);
  with_second = 0;
  disabled = "false";
  check_choice(&order, NULL, 0, 0);
  disabled = &boolean_false;
  security = "Open";
  check_choice(&order, "first", 1, 0);
  security = "OWE";
  check_choice(&order, "first", 1, 1);
  security = NULL;
  check_choice(&order, "first", 0, 0);
  check_choice("invalid", NULL, 0, 0);
  puts("supplicant: 13 synthetic policy cases passed");
  return 0;
}
