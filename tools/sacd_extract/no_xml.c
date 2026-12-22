/* Replaces scarletbook_xml.c, which needs libxml2. The app never asks for the
 * XML export. GPL-2.0, as sacd-ripper. */
#include <stdio.h>

#include "scarletbook.h"
#include "scarletbook_xml.h"

int write_metadata_xml(scarletbook_handle_t *handle, const char *metadata_file_path_unique)
{
    (void)handle;
    (void)metadata_file_path_unique;
    fprintf(stderr, "sacd_extract: this build has no XML metadata export\n");
    return -1;
}
