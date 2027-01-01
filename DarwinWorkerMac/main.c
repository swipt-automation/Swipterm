#include <LibSwiptermDarwinWorker/darwin_worker.h>

#include <mach/mach.h>
#include <mach/mach_error.h>
#include <stdio.h>
#include <stdlib.h>

int main(void) {
    mach_port_array_t ports = NULL;
    mach_msg_type_number_t count = 0;
    kern_return_t result = mach_ports_lookup(mach_task_self(), &ports, &count);
    if (result != KERN_SUCCESS) {
        fprintf(stderr, "DarwinWorker: mach_ports_lookup: %s (%d)\n", mach_error_string(result), result);
        return EXIT_FAILURE;
    }
    if (count == 0 || !MACH_PORT_VALID(ports[0])) {
        fprintf(stderr, "DarwinWorker: started without a bootstrap port\n");
        return EXIT_FAILURE;
    }
    mach_port_t bootstrap = ports[0];
    vm_deallocate(mach_task_self(), (vm_address_t)ports, count * sizeof(*ports));
    darwin_worker_run(bootstrap);
}
