#include "app.pb-c.h"
#include "native.h"
#include <stdbool.h>
#include <stdint.h>



AEROGEL_FBYTEFN(test_packing, packed_struct PackingTest {
    aerogel_integer value;
    aerogel_string name;
    bool is_active;
    packed_struct {
        aerogel_integer age;
        packed_struct {
            aerogel_string first_name;
            aerogel_string last_name;
        } parent;
    } child;
    aerogel_array(aerogel_integer) numbers;
})
{
    const struct PackingTest *test = input;
    printf("[NATIVE]");
    printf("PackingTest:\n");
    printf("  value: %d\n", test->value.value);
    printf("  name: %.*s\n", test->name.size, test->name.data ? test->name.data : "NULL");
    printf("  is_active: %s\n", test->is_active ? "true" : "false");
    printf("  child:\n");
    printf("    age: %d\n", test->child.age.value);
    printf("    parent:\n");
    printf("      first_name: %.*s\n", test->child.parent.first_name.size, test->child.parent.first_name.data ? test->child.parent.first_name.data : "NULL");
    printf("      last_name: %.*s\n", test->child.parent.last_name.size, test->child.parent.last_name.data ? test->child.parent.last_name.data : "NULL");
    printf("  numbers:\n");
    for (size_t i = 0; i < test->numbers.size; i++) {
        printf("    %d\n", test->numbers.data[i].value);
    }

}

AEROGEL_FFN(test_unpacking, packed_struct {
    aerogel_string name;
}, packed_struct {
    aerogel_string reply;
    aerogel_integer result;
    aerogel_float value;
    packed_struct {
        aerogel_integer id;
        packed_struct {
            aerogel_string description;
            aerogel_boolean is_valid;
        } details;
    } extra_info;
}) {
    *output = malloc(sizeof(**output));
    *outputSize = sizeof(**output);
    printf("[NATIVE] Unpacking Test:\n");
    printf("  Name: %.*s\n", input->name.size, input->name.data ? input->name.data : "NULL");
    (*output)->reply = _as("Hello from native code");
    (*output)->result = _ai(123);
    (*output)->value = _af(3.14159);
    (*output)->extra_info.id = _ai(456);
    (*output)->extra_info.details.description = _as("extra info");
    (*output)->extra_info.details.is_valid = _ab(true);
    printf("<-- FIN -->\n");
    // printf("  Reply: %.*s\n", output->reply.size, output->reply.data ? output->reply.data : "NULL");
}

void hello(const HelloInput *input, HelloOutput *output)
{
    // Simple implementation that just sets the result to the length of the name
    printf("[NATIVE] Hello called with name: %s\n", input->name ? input->name : "NULL");
    output->result = 42;
}

AEROGEL_MESSAGE_HANDLER {
    printf("[NATIVE] Received message %.*s\n", inputDataSize, inputData);
}